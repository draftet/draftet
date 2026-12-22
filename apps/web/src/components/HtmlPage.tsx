import React from "react";
import { cageFrameDocument, frameDocument, frameRequest, themeCss } from "../htmlFrame.mjs";
import { agentService, errorMessage } from "../services";
import { getActiveTheme, useThemeVersion } from "../themeRuntime";

// Resolves chained `var(--...)` references directly against `getActiveTheme().vars` and computed
// root tokens, because some browsers return unexpanded `var(...)` strings from `getComputedStyle`.
function makeTokenReader(style: CSSStyleDeclaration, themeVars: Record<string, string>) {
  const read = (name: string, depth = 0): string => {
    if (name in themeVars) return themeVars[name];
    const raw = style.getPropertyValue(name).trim();
    if (!raw || depth >= 4 || !raw.includes("var(")) return raw;
    return raw.replace(/var\((--[a-z0-9-]+)\)/g, (match, ref: string) => read(ref, depth + 1) || match);
  };
  return (name: string) => read(name, 0);
}

/**
 * The app's theme for a framed page (`htmlFrame.mjs`), with the active light/dark mode and
 * the text size and line height of `element`, where it sits, when given.
 */
export function appTheme(element?: Element | null): string {
  const root = document.documentElement;
  const style = getComputedStyle(root);
  const text = element ? getComputedStyle(element) : null;
  const { mode, vars } = getActiveTheme();
  return themeCss(
    makeTokenReader(style, vars),
    text ? { fontSize: text.fontSize, lineHeight: text.lineHeight, mode } : { mode },
  );
}

/** Pushes live theme CSS updates into a framed document without reloading the iframe. */
export function useFrameThemeSync(
  frame: React.RefObject<HTMLIFrameElement | null>,
  box?: React.RefObject<HTMLElement | null>,
  ready = true,
) {
  const themeVersion = useThemeVersion();
  React.useLayoutEffect(() => {
    if (!ready) return;
    const push = () => {
      const target = frame.current?.contentWindow;
      if (!target) return;
      const { mode } = getActiveTheme();
      target.postMessage({ draftet: "theme", mode, css: appTheme(box?.current) }, "*");
    };
    push();
    const el = frame.current;
    el?.addEventListener("load", push);
    return () => el?.removeEventListener("load", push);
  }, [frame, box, themeVersion, ready]);
}

/**
 * Tracks a framed page's content height plus a `ready` flag (for zero-flash reveal once the first
 * size message arrives, with a short fallback timeout). Also handles external link clicks.
 */
export function useFrameSizing(
  frame: React.RefObject<HTMLIFrameElement | null>,
  initial: number,
  resetKey?: string | null,
): { height: number; ready: boolean } {
  const [height, setHeight] = React.useState(initial);
  const [ready, setReady] = React.useState(false);

  React.useEffect(() => {
    setReady(false);
    const fallback = window.setTimeout(() => setReady(true), 220);
    return () => window.clearTimeout(fallback);
  }, [resetKey]);

  React.useEffect(() => {
    const onMessage = (event: MessageEvent) => {
      if (!frame.current || event.source !== frame.current.contentWindow) return;
      const request = frameRequest(event.data);
      if (request && "height" in request) {
        setHeight(request.height);
        setReady(true);
      } else if (request) {
        window.open(request.link, "_blank", "noopener,noreferrer");
      }
    };
    window.addEventListener("message", onMessage);
    return () => window.removeEventListener("message", onMessage);
  }, [frame]);

  return { height, ready };
}

/**
 * A framed page's height as it reports it, starting at `initial`; links it hands over open in a
 * new tab.
 */
export function useFrameHeight(frame: React.RefObject<HTMLIFrameElement | null>, initial: number): number {
  return useFrameSizing(frame, initial).height;
}

/** Drag-to-resize footer bar for inline custom frames, with a one-click "Fit content" reset. */
export function FrameResizeHandle({
  currentHeight,
  hasFixedHeight,
  disabled,
  onLiveHeight,
  onCommitHeight,
  onResetHeight,
}: {
  currentHeight: number;
  hasFixedHeight: boolean;
  disabled?: boolean;
  onLiveHeight: (next: number | null) => void;
  onCommitHeight: (next: number) => void;
  onResetHeight: () => void;
}) {
  const [dragging, setDragging] = React.useState(false);

  function onPointerDown(event: React.PointerEvent<HTMLDivElement>) {
    if (disabled || event.button !== 0) return;
    event.preventDefault();
    const startY = event.clientY;
    const startHeight = currentHeight;
    let latest = startHeight;
    setDragging(true);

    const onMove = (moveEvent: PointerEvent) => {
      latest = Math.max(80, Math.min(2400, Math.round(startHeight + (moveEvent.clientY - startY))));
      onLiveHeight(latest);
    };

    const onUp = () => {
      window.removeEventListener("pointermove", onMove);
      window.removeEventListener("pointerup", onUp);
      window.removeEventListener("pointercancel", onUp);
      setDragging(false);
      onLiveHeight(null);
      if (latest !== startHeight) onCommitHeight(latest);
    };

    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointerup", onUp);
    window.addEventListener("pointercancel", onUp);
  }

  return (
    <div
      className={`html-frame-resize${dragging ? " is-dragging" : ""}${hasFixedHeight ? " has-fixed-height" : ""}`}
      onPointerDown={onPointerDown}
      title="Drag to resize height"
      role="separator"
      aria-orientation="horizontal"
      aria-label="Resize frame height"
    >
      <span className="html-frame-resize-bar" />
      {hasFixedHeight && (
        <button
          type="button"
          className="html-frame-fit-btn"
          disabled={disabled}
          onPointerDown={(event) => event.stopPropagation()}
          onClick={(event) => {
            event.stopPropagation();
            onResetHeight();
          }}
        >
          Fit content
        </button>
      )}
    </div>
  );
}

// Pages never change once shown.
const loaded = new Map<string, Promise<string>>();

function loadPage(sessionId: string, activityId: string) {
  let page = loaded.get(activityId);
  if (!page) {
    page = agentService.html(sessionId, activityId);
    page.catch(() => loaded.delete(activityId));
    loaded.set(activityId, page);
  }
  return page;
}

/** A page an agent showed in a session (`show_html`), framed as `htmlFrame.mjs` says. */
export function HtmlPage({ sessionId, activityId, title, height }: { sessionId: string; activityId: string; title: string; height: number }) {
  const frame = React.useRef<HTMLIFrameElement>(null);
  const [page, setPage] = React.useState<string | null>(null);
  const [error, setError] = React.useState<string | null>(null);
  const { height: frameHeight, ready } = useFrameSizing(frame, height, page);
  useFrameThemeSync(frame, undefined, page !== null);

  React.useEffect(() => {
    let current = true;
    loadPage(sessionId, activityId).then(
      (html) => current && setPage(cageFrameDocument(frameDocument(html, { theme: appTheme() }))),
      (err) => current && setError(errorMessage(err)),
    );
    return () => {
      current = false;
    };
  }, [sessionId, activityId]);

  if (error) return <div className="agent-html-error">{error}</div>;
  return (
    <div className={`html-frame${ready ? " is-ready" : " is-pending"}`} style={{ height: frameHeight }}>
      {page !== null && <iframe ref={frame} title={title} sandbox="allow-scripts allow-forms" srcDoc={page} />}
    </div>
  );
}
