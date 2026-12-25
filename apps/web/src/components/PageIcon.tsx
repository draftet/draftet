import { Icon } from "@iconify/react";
import React from "react";
import { iconData, useCustomEmoji, useIconSet } from "../emoji";
import { colorAttributes } from "../colors.mjs";
import { parseIcon, type PageIconValue } from "../pageIcon.mjs";
import { fileService } from "../services";

/** Uploaded icons as object URLs, loaded once per file. */
const fileUrls = new Map<string, Promise<string>>();

function useFileUrl(fileAssetId: string | null): string | null {
  const [url, setUrl] = React.useState<string | null>(null);
  React.useEffect(() => {
    setUrl(null);
    if (!fileAssetId) return;
    let active = true;
    let loading = fileUrls.get(fileAssetId);
    if (!loading) {
      loading = fileService.loadImage(fileAssetId).then((blob) => URL.createObjectURL(blob));
      loading.catch(() => fileUrls.delete(fileAssetId));
      fileUrls.set(fileAssetId, loading);
    }
    loading.then((loaded) => { if (active) setUrl(loaded); }, () => undefined);
    return () => { active = false; };
  }, [fileAssetId]);
  return url;
}

/**
 * A page's or callout's icon (`pageIcon.mjs`): an emoji, an icon of the picker's set, an uploaded
 * image or a custom emoji, `size` pixels square. Nothing when there's no readable icon.
 */
export function PageIcon({ value, size = 18, className, flush = false }: {
  value: unknown;
  size?: number;
  className?: string;
  /** An emoji's drawn left edge on the box's left edge, to line up with text below it. */
  flush?: boolean;
}) {
  const icon = typeof value === "string" ? parseIcon(value) : (value as PageIconValue | null);
  if (!icon) return null;
  const style = { "--icon-size": `${size}px` } as React.CSSProperties;
  const classes = ["page-icon-value", className].filter(Boolean).join(" ");
  switch (icon.kind) {
    case "emoji":
      return <EmojiIcon className={classes} style={style} emoji={icon.emoji} flush={flush} />;
    case "icon":
      return <SetIcon className={classes} style={style} name={icon.name} color={icon.color} size={size} />;
    case "file":
      return <FileIcon className={classes} style={style} fileAssetId={icon.fileAssetId} />;
    case "custom":
      return <CustomEmojiIcon className={classes} style={style} id={icon.id} />;
  }
}

function EmojiIcon({ className, style, emoji, flush }: { className: string; style: React.CSSProperties; emoji: string; flush: boolean }) {
  const ref = React.useRef<HTMLSpanElement>(null);
  const [shift, setShift] = React.useState(0);
  React.useLayoutEffect(() => {
    if (!flush || !ref.current) return;
    const { fontSize, fontFamily } = getComputedStyle(ref.current);
    const font = `${fontSize} ${fontFamily}`;
    // Measured in the emoji font, once it's loaded.
    let current = true;
    void document.fonts.load(font, emoji).catch(() => undefined).then(() => {
      if (current) setShift(-emojiInkLeft(emoji, font));
    });
    return () => { current = false; };
  }, [emoji, flush, (style as Record<string, unknown>)["--icon-size"]]);
  return <span ref={ref} className={className} data-kind="emoji" style={shift ? { ...style, marginLeft: shift } : style} role="img" aria-hidden="true">{emoji}</span>;
}

const inkLefts = new Map<string, number>();

/**
 * How far right of its start an emoji is drawn, in pixels: a font leaves space beside its glyphs,
 * different per emoji. Drawn on a canvas, the first column with any ink.
 */
function emojiInkLeft(emoji: string, font: string): number {
  const key = `${font}|${emoji}`;
  const known = inkLefts.get(key);
  if (known !== undefined) return known;
  const size = parseFloat(font) || 16;
  const canvas = document.createElement("canvas");
  canvas.width = Math.ceil(size * 2);
  canvas.height = Math.ceil(size * 2);
  const context = canvas.getContext("2d", { willReadFrequently: true });
  let left = 0;
  if (context) {
    const origin = Math.round(size / 2);
    context.font = font;
    context.textBaseline = "middle";
    context.fillText(emoji, origin, size);
    const { data, width, height } = context.getImageData(0, 0, canvas.width, canvas.height);
    search: for (let x = 0; x < width; x += 1) {
      for (let y = 0; y < height; y += 1) {
        if (data[(y * width + x) * 4 + 3] > 24) {
          left = x - origin;
          break search;
        }
      }
    }
  }
  inkLefts.set(key, left);
  return left;
}

function SetIcon({ className, style, name, color, size }: { className: string; style: React.CSSProperties; name: string; color: string | null; size: number }) {
  const set = useIconSet();
  const data = set ? iconData(set, name) : null;
  const { style: colorStyle, ...colored } = colorAttributes(color);
  return <span className={className} data-kind="icon" {...colored} style={{ ...style, ...colorStyle }} aria-hidden="true">
    {data && <Icon icon={data} width={size} height={size} />}
  </span>;
}

function FileIcon({ className, style, fileAssetId }: { className: string; style: React.CSSProperties; fileAssetId: string }) {
  const url = useFileUrl(fileAssetId);
  return <span className={className} data-kind="file" style={style} aria-hidden="true">{url && <img src={url} alt="" />}</span>;
}

function CustomEmojiIcon({ className, style, id }: { className: string; style: React.CSSProperties; id: string }) {
  const custom = useCustomEmoji(id);
  return <span className={className} data-kind="custom" style={style} aria-hidden="true" title={custom ? `:${custom.emoji.name}:` : undefined}>
    {custom?.url ? <img src={custom.url} alt="" /> : null}
  </span>;
}

/** A custom emoji in text: its image, or `:name:` until it has loaded or when it's gone. */
export function InlineCustomEmoji({ id, label }: { id: string; label: string }) {
  const custom = useCustomEmoji(id);
  const name = custom ? `:${custom.emoji.name}:` : label;
  return custom?.url
    ? <img className="inline-custom-emoji" src={custom.url} alt={name} title={name} draggable={false} />
    : <span className="inline-custom-emoji-missing">{name}</span>;
}
