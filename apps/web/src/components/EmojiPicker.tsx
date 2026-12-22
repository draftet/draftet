import * as Picker from "emoji-picker-react/primitives";
import React from "react";
import { frequentEmoji, loadEmojiDataset, loadEmojiFont, pickerCustomEmoji, preferredSkinTone, rememberEmoji, setPreferredSkinTone, supportedEmojiVersion, unifiedToNative, useCustomEmojis } from "../emoji";
import { appIcons } from "../icons";
import { AppIcon } from "./AppIcon";

const icon = (glyph: typeof appIcons.page) => <AppIcon icon={glyph} size={17} />;

/** Every category in one list; the bar at the bottom jumps to them. */
const CATEGORIES = [
  { category: Picker.Categories.SUGGESTED, name: "Frequently used", icon: icon(appIcons.clock) },
  { category: Picker.Categories.CUSTOM, name: "Workspace", icon: icon(appIcons.star) },
  { category: Picker.Categories.SMILEYS_PEOPLE, name: "Smileys & people", icon: icon(appIcons.emojiHappy) },
  { category: Picker.Categories.ANIMALS_NATURE, name: "Animals & nature", icon: icon(appIcons.leaf) },
  { category: Picker.Categories.FOOD_DRINK, name: "Food & drink", icon: icon(appIcons.burger) },
  { category: Picker.Categories.TRAVEL_PLACES, name: "Travel & places", icon: icon(appIcons.car) },
  { category: Picker.Categories.ACTIVITIES, name: "Activities", icon: icon(appIcons.puzzle) },
  { category: Picker.Categories.OBJECTS, name: "Objects", icon: icon(appIcons.lightBulb) },
  { category: Picker.Categories.SYMBOLS, name: "Symbols", icon: icon(appIcons.heart) },
  { category: Picker.Categories.FLAGS, name: "Flags", icon: icon(appIcons.flag) },
];

/**
 * emoji-picker-react's parts, styled with the app's tokens (`.emoji-picker` in the CSS). A pick is
 * the emoji itself, or a custom emoji's id.
 */
export function EmojiPicker({ onPick }: { onPick(pick: { unicode: string } | { customId: string }): void }) {
  const custom = useCustomEmojis();
  const customEmojis = React.useMemo(() => pickerCustomEmoji(custom), [custom]);
  const suggested = React.useMemo(() => frequentEmoji(), []);
  const [skinTone, setSkinTone] = React.useState(preferredSkinTone);
  const dark = document.documentElement.dataset.theme === "dark";
  // The picker hides emoji its font can't draw: it checks once the font has loaded.
  const [fontReady, setFontReady] = React.useState(false);
  React.useEffect(() => {
    let current = true;
    void loadEmojiFont().then(() => { if (current) setFontReady(true); });
    return () => { current = false; };
  }, []);

  async function random() {
    const dataset = (await loadEmojiDataset()).default;
    const version = await supportedEmojiVersion();
    const all = Object.entries(dataset.emojis)
      .filter(([category]) => category !== "custom")
      .flatMap(([, emojis]) => emojis.filter((emoji) => parseFloat(emoji.a) <= version));
    const emoji = all[Math.floor(Math.random() * all.length)];
    if (!emoji) return;
    rememberEmoji(emoji.u);
    onPick({ unicode: unifiedToNative(emoji.u) });
  }

  if (!fontReady) return <p className="icon-picker-note">Loading emoji…</p>;

  return <Picker.Root
    appearance="default"
    colorScheme={dark ? "dark" : "light"}
    className="emoji-picker"
    emojiData={loadEmojiDataset}
    customEmojis={customEmojis}
    categories={CATEGORIES}
    suggestedEmojis={suggested}
    skinTone={skinTone}
    onSkinToneChange={(tone) => {
      setSkinTone(tone);
      setPreferredSkinTone(tone);
    }}
    autoFocusSearch
    labels={{ searchPlaceholder: "Filter…", searchLabel: "Filter emoji" }}
    onEmojiClick={(emoji) => {
      rememberEmoji(emoji.isCustom ? emoji.emoji : emoji.unifiedWithoutSkinTone);
      onPick(emoji.isCustom ? { customId: emoji.emoji } : { unicode: emoji.emoji });
    }}
  >
    <div className="emoji-picker-toolbar">
      <Picker.Search>
        <Picker.SkinTone />
      </Picker.Search>
      <button type="button" className="icon-picker-tool" aria-label="Random emoji" title="Random emoji" onClick={() => void random()}>
        <AppIcon icon={appIcons.sparkles} size={16} />
      </button>
    </div>
    <Picker.Viewport>
      <Picker.List />
      <Picker.Empty />
      <Picker.Loading />
      <Picker.LoadError />
    </Picker.Viewport>
    <Picker.CategoryNav />
  </Picker.Root>;
}

