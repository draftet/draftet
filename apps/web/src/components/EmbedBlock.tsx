import React from "react";
import type { StoredBlock } from "db-js";
import { useAppStore } from "../appStore";
import { hasCapability } from "../authorization";
import { resolveEmbedUrl } from "../embedUrl.mjs";
import { appIcons } from "../icons";
import { errorMessage } from "../services";
import { AppIcon } from "./AppIcon";

const MIN_EMBED_HEIGHT = 160;
const MAX_EMBED_HEIGHT = 1400;
const DEFAULT_EMBED_HEIGHT = 400;
const MIN_EMBED_WIDTH = 25;
const MAX_EMBED_WIDTH = 250;

/** What the embed block edits in place, opened from the block menu. */
export type EmbedEditor = "url" | "caption" | null;

function parseHeight(value: unknown): number | null {
  if (value === null || value === undefined || value === "") return null;
  const n = typeof value === "number" ? value : Number(value);
  if (!Number.isFinite(n)) return null;
  return Math.max(MIN_EMBED_HEIGHT, Math.min(MAX_EMBED_HEIGHT, Math.round(n)));
}

function parseWidth(value: unknown): number | null {
  if (value === null || value === undefined || value === "") return null;
  const n = typeof value === "number" ? value : Number(value);
  if (!Number.isFinite(n)) return null;
  const clamped = Math.max(MIN_EMBED_WIDTH, Math.min(MAX_EMBED_WIDTH, Math.round(n)));
  return clamped === 100 ? null : clamped;
}

/**
 * External `https://` URL embed block (`type: "embed"`): embeds third-party pages such as
 * YouTube, Vimeo, Loom, Figma, or generic HTTPS URLs inside a frameless rounded iframe.
 * Video embeds default to a responsive 16:9 aspect ratio until manually resized vertically.
 * Link, caption, open-original, and reset-size actions live in the standard block handle menu.
 */
export function EmbedBlock({
  block,
  pageId,
  editor,
  pending,
  onCloseEditor,
  onLiveWidthChange,
  onUpdateProperties,
}: {
  block: StoredBlock;
  pageId: string;
  editor: EmbedEditor;
  pending: boolean;
  onCloseEditor: () => void;
  onLiveWidthChange?: (width: number | null) => void;
  onUpdateProperties: (properties: Record<string, unknown>) => Promise<void>;
}) {
  const editable = useAppStore((state) => hasCapability(state.authorization.access.resources[pageId], "edit_content"));
  const savedUrl = typeof block.properties.url === "string" ? block.properties.url : "";
  const savedHeight = parseHeight(block.properties.height);
  const savedWidth = parseWidth(block.properties.width);
  const savedCaption = typeof block.properties.caption === "string" ? block.properties.caption : "";

  const [editingUrl, setEditingUrl] = React.useState(savedUrl === "" && editable);
  const [urlDraft, setUrlDraft] = React.useState(savedUrl);
  const [captionDraft, setCaptionDraft] = React.useState(savedCaption);
  const [height, setHeight] = React.useState<number | null>(savedHeight);
  const [width, setWidth] = React.useState<number | null>(savedWidth);
  const [resizing, setResizing] = React.useState<"height" | "width" | null>(null);
  const [error, setError] = React.useState<string | null>(null);
  const figureRef = React.useRef<HTMLElement>(null);
  const frameRef = React.useRef<HTMLDivElement>(null);
  const captionInputRef = React.useRef<HTMLInputElement>(null);

  React.useEffect(() => {
    setUrlDraft(savedUrl);
  }, [savedUrl]);

  React.useEffect(() => {
    setCaptionDraft(savedCaption);
  }, [savedCaption]);

  React.useEffect(() => {
    setHeight(savedHeight);
  }, [savedHeight]);

  React.useEffect(() => {
    setWidth(savedWidth);
  }, [savedWidth]);

  React.useEffect(() => {
    if (editor === "url" && editable) setEditingUrl(true);
    if (editor === "caption" && editable) captionInputRef.current?.focus();
  }, [editor, editable]);

  const resolved = savedUrl ? resolveEmbedUrl(savedUrl) : null;
  const showUrlEditor = editable && (editingUrl || editor === "url");

  function closeUrlEditor() {
    setEditingUrl(false);
    setError(null);
    if (editor === "url") onCloseEditor();
  }

  async function saveUrl(event: React.FormEvent) {
    event.preventDefault();
    const check = resolveEmbedUrl(urlDraft);
    if (check.error) {
      setError(check.error);
      return;
    }
    setError(null);
    try {
      await onUpdateProperties({
        url: check.originalUrl,
        height: savedHeight,
        width: savedWidth,
        caption: savedCaption,
      });
      closeUrlEditor();
    } catch (reason) {
      setError(errorMessage(reason));
    }
  }

  async function saveCaption() {
    const trimmed = captionDraft.trim();
    if (trimmed !== savedCaption && savedUrl) {
      try {
        await onUpdateProperties({
          url: savedUrl,
          height: savedHeight,
          width: savedWidth,
          caption: trimmed,
        });
      } catch (reason) {
        setError(errorMessage(reason));
      }
    }
    if (editor === "caption") onCloseEditor();
  }

  function startHeightResize(event: React.PointerEvent<HTMLDivElement>) {
    if (!editable || pending) return;
    event.preventDefault();
    const measured = frameRef.current?.getBoundingClientRect().height;
    const startHeight = height ?? (measured && measured > 0 ? Math.round(measured) : DEFAULT_EMBED_HEIGHT);
    const startY = event.clientY;
    let latestHeight = startHeight;
    setResizing("height");

    const onMove = (moveEvent: PointerEvent) => {
      latestHeight = Math.max(MIN_EMBED_HEIGHT, Math.min(MAX_EMBED_HEIGHT, Math.round(startHeight + (moveEvent.clientY - startY))));
      setHeight(latestHeight);
    };
    const onUp = () => {
      window.removeEventListener("pointermove", onMove);
      window.removeEventListener("pointerup", onUp);
      window.removeEventListener("pointercancel", onUp);
      setResizing(null);
      if (latestHeight !== savedHeight && savedUrl) {
        onUpdateProperties({
          url: savedUrl,
          height: latestHeight,
          width: width,
          caption: savedCaption,
        }).catch((reason) => {
          setHeight(savedHeight);
          setError(errorMessage(reason));
        });
      }
    };

    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointerup", onUp);
    window.addEventListener("pointercancel", onUp);
  }

  function startWidthResize(side: "left" | "right", event: React.PointerEvent<HTMLDivElement>) {
    if (!editable || pending) return;
    const colRect = figureRef.current?.getBoundingClientRect();
    const frameRect = frameRef.current?.getBoundingClientRect();
    if (!colRect || !frameRect || colRect.width <= 0 || frameRect.width <= 0) return;
    event.preventDefault();
    const pane = figureRef.current?.closest<HTMLElement>(".content-shell, .page-peek-content");
    const paneWidth = pane ? pane.getBoundingClientRect().width : window.innerWidth;
    const maxPx = Math.min(colRect.width * (MAX_EMBED_WIDTH / 100), Math.max(colRect.width, paneWidth - 128));
    const minPx = colRect.width * (MIN_EMBED_WIDTH / 100);
    const startX = event.clientX;
    const startEdge = side === "right" ? frameRect.right : frameRect.left;
    let latestWidth: number | null = width;
    setResizing("width");

    const onMove = (moveEvent: PointerEvent) => {
      const dx = moveEvent.clientX - startX;
      let targetPx: number;
      if (side === "right") {
        const rightEdge = startEdge + dx;
        targetPx = rightEdge > colRect.right ? colRect.width + 2 * (rightEdge - colRect.right) : rightEdge - colRect.left;
      } else {
        const leftEdge = startEdge + dx;
        targetPx = leftEdge < colRect.left ? colRect.width + 2 * (colRect.left - leftEdge) : colRect.width;
      }
      const clampedPx = Math.max(minPx, Math.min(maxPx, targetPx));
      const pct = Math.max(MIN_EMBED_WIDTH, Math.min(MAX_EMBED_WIDTH, Math.round((clampedPx / colRect.width) * 100)));
      latestWidth = pct >= 98 && pct <= 102 ? null : pct;
      setWidth(latestWidth);
      onLiveWidthChange?.(latestWidth);
    };
    const onUp = () => {
      window.removeEventListener("pointermove", onMove);
      window.removeEventListener("pointerup", onUp);
      window.removeEventListener("pointercancel", onUp);
      setResizing(null);
      if (latestWidth !== savedWidth && savedUrl) {
        onUpdateProperties({
          url: savedUrl,
          height: height,
          width: latestWidth,
          caption: savedCaption,
        }).catch((reason) => {
          setWidth(savedWidth);
          onLiveWidthChange?.(savedWidth);
          setError(errorMessage(reason));
        });
      }
    };

    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointerup", onUp);
    window.addEventListener("pointercancel", onUp);
  }

  if (showUrlEditor) {
    return (
      <form
        className="embed-block-editor"
        onSubmit={(event) => void saveUrl(event)}
        onKeyDown={(event) => {
          if (event.key === "Escape" && savedUrl) {
            event.preventDefault();
            closeUrlEditor();
          }
        }}
      >
        <div className="embed-block-editor-row">
          <span className="embed-block-editor-icon" aria-hidden="true">
            <AppIcon icon={appIcons.link} size={15} />
          </span>
          <input
            type="url"
            autoFocus
            required
            aria-label="Embed URL"
            placeholder="Paste an https:// link (YouTube, Vimeo, Loom, Figma, or any page)…"
            value={urlDraft}
            disabled={pending}
            onChange={(event) => setUrlDraft(event.currentTarget.value)}
          />
          <button type="submit" className="embed-block-submit" disabled={pending}>
            Embed
          </button>
          {savedUrl && (
            <button
              type="button"
              className="embed-block-cancel"
              aria-label="Cancel"
              title="Cancel"
              disabled={pending}
              onClick={closeUrlEditor}
            >
              <AppIcon icon={appIcons.close} size={14} />
            </button>
          )}
        </div>
        {error && <p className="view-settings-error" role="alert">{error}</p>}
      </form>
    );
  }

  if (!savedUrl || !resolved || resolved.error) {
    if (!editable) return null;
    return (
      <button type="button" className="embed-block-placeholder" disabled={pending} onClick={() => setEditingUrl(true)}>
        <AppIcon icon={appIcons.link} size={15} />
        <span>{resolved?.error || "Embed a link (YouTube, Vimeo, Loom, Figma, or any https:// page)…"}</span>
      </button>
    );
  }

  const useVideoAspect = height === null && resolved.isVideo;
  const isWide = width !== null && width > 100;
  const widthStyle = width !== null ? ({ "--block-width": `${width}%` } as React.CSSProperties) : undefined;
  const frameStyle: React.CSSProperties = {
    ...(useVideoAspect ? {} : { height: height ?? DEFAULT_EMBED_HEIGHT }),
    ...widthStyle,
  };

  return (
    <figure ref={figureRef} className="embed-block" data-resizing={resizing ?? undefined}>
      <div
        ref={frameRef}
        className="embed-block-frame"
        data-aspect={useVideoAspect ? "video" : undefined}
        data-has-width={width !== null ? "true" : undefined}
        data-wide={isWide ? "true" : undefined}
        style={frameStyle}
      >
        <iframe
          src={resolved.embedUrl}
          title={savedCaption || `Embedded ${resolved.provider}`}
          sandbox="allow-scripts allow-same-origin allow-forms allow-popups allow-popups-to-escape-sandbox allow-presentation allow-pointer-lock"
          referrerPolicy="strict-origin-when-cross-origin"
          allow="accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture; fullscreen"
          loading="lazy"
        />
        {resizing && <div className="embed-block-resize-shield" data-axis={resizing} aria-hidden="true" />}
        {editable && (
          <>
            {isWide && (
              <div
                className="block-resize-edge block-resize-edge-left"
                role="separator"
                aria-orientation="vertical"
                aria-label="Resize embed width"
                onPointerDown={(event) => startWidthResize("left", event)}
              >
                <span className="block-resize-pill" aria-hidden="true" />
              </div>
            )}
            <div
              className="block-resize-edge block-resize-edge-right"
              role="separator"
              aria-orientation="vertical"
              aria-label="Resize embed width"
              onPointerDown={(event) => startWidthResize("right", event)}
            >
              <span className="block-resize-pill" aria-hidden="true" />
            </div>
            <div
              className="block-resize-edge block-resize-edge-bottom"
              role="separator"
              aria-orientation="horizontal"
              aria-label="Resize embed height"
              onPointerDown={startHeightResize}
            >
              <span className="block-resize-pill" aria-hidden="true" />
            </div>
          </>
        )}
      </div>
      {(savedCaption || (editable && editor === "caption")) && (
        <figcaption
          className="embed-block-caption"
          data-wide={isWide ? "true" : undefined}
          style={isWide ? widthStyle : undefined}
        >
          {editable ? (
            <input
              ref={captionInputRef}
              type="text"
              aria-label="Embed caption"
              placeholder="Write a caption…"
              value={captionDraft}
              disabled={pending}
              onChange={(event) => setCaptionDraft(event.currentTarget.value)}
              onBlur={() => void saveCaption()}
              onKeyDown={(event) => {
                if (event.key === "Enter") {
                  event.preventDefault();
                  event.currentTarget.blur();
                } else if (event.key === "Escape") {
                  event.preventDefault();
                  setCaptionDraft(savedCaption);
                  if (editor === "caption") onCloseEditor();
                  event.currentTarget.blur();
                }
              }}
            />
          ) : (
            savedCaption
          )}
        </figcaption>
      )}
      {error && <p className="view-settings-error" role="alert">{error}</p>}
    </figure>
  );
}
