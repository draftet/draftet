import React from "react";
import type { StoredBlock } from "db-js";
import { useAppStore } from "../appStore";
import { hasCapability } from "../authorization";
import { cageFrameDocument, frameDocument } from "../htmlFrame.mjs";
import { appIcons } from "../icons";
import { errorMessage } from "../services";
import { AppIcon } from "./AppIcon";
import { FrameResizeHandle, appTheme, useFrameSizing, useFrameThemeSync } from "./HtmlPage";

/**
 * A block of HTML in a sandboxed frame without network access (`htmlFrame.mjs`), looking like
 * part of the page. It reads no data: an app does (`AppEmbed`).
 */
export function HtmlBlock({ block, pageId, pending, onUpdateProperties }: {
  block: StoredBlock;
  /** The page it's on: who can edit it edits the block. */
  pageId: string;
  pending: boolean;
  onUpdateProperties: (properties: Record<string, unknown>) => Promise<void>;
}) {
  const editable = useAppStore((state) => hasCapability(state.authorization.access.resources[pageId], "edit_content"));
  const saved = typeof block.properties.html === "string" ? block.properties.html : "";
  const savedHeight = typeof block.properties.height === "number" ? block.properties.height : null;
  const [editing, setEditing] = React.useState(saved === "" && editable);
  const [liveHeight, setLiveHeight] = React.useState<number | null>(null);

  return (
    <div className="html-block">
      {editing ? (
        <HtmlEditor
          saved={saved}
          pending={pending}
          onCancel={() => setEditing(false)}
          onSave={async (html) => {
            await onUpdateProperties({ html, ...(savedHeight ? { height: savedHeight } : {}) });
            setEditing(false);
          }}
        />
      ) : (
        editable && (
          <button type="button" className="html-block-edit" aria-label="Edit HTML" title="Edit HTML" disabled={pending} onClick={() => setEditing(true)}>
            <AppIcon icon={appIcons.code} size={14} />
          </button>
        )
      )}
      <HtmlFrame
        key={saved}
        html={saved}
        fixedHeight={liveHeight ?? savedHeight}
        editable={editable}
        pending={pending}
        hasFixedHeight={savedHeight !== null}
        onLiveHeight={setLiveHeight}
        onCommitHeight={(next) => {
          void onUpdateProperties({ html: saved, height: next });
        }}
        onResetHeight={() => {
          void onUpdateProperties({ html: saved, height: null });
        }}
      />
    </div>
  );
}

function HtmlEditor({ saved, pending, onCancel, onSave }: { saved: string; pending: boolean; onCancel: () => void; onSave: (html: string) => Promise<void> }) {
  const [html, setHtml] = React.useState(saved);
  const [error, setError] = React.useState<string | null>(null);

  return (
    <form
      className="html-block-editor"
      onSubmit={(event) => {
        event.preventDefault();
        setError(null);
        onSave(html).catch((reason) => setError(errorMessage(reason)));
      }}
    >
      <textarea aria-label="HTML" spellCheck={false} value={html} disabled={pending} onChange={(event) => setHtml(event.currentTarget.value)} />
      <p className="html-block-help">{THEME_HELP}</p>
      {error && <p className="view-settings-error" role="alert">{error}</p>}
      <div className="html-block-actions">
        <button type="button" disabled={pending} onClick={onCancel}>Cancel</button>
        <button type="submit" className="view-query-save" disabled={pending}>Save</button>
      </div>
    </form>
  );
}

/** How framed HTML fits the page it's on. */
export const THEME_HELP =
  "It shows as part of the page, in its font and text size: leave out backgrounds, borders and side padding on the page itself, and use the theme's colors, such as var(--foreground), var(--muted-foreground), var(--border), var(--primary) and var(--chart-1) to var(--chart-6), with var(--radius) for corners. No vh heights: it grows with its content.";

function HtmlFrame({
  html,
  fixedHeight,
  editable,
  pending,
  hasFixedHeight,
  onLiveHeight,
  onCommitHeight,
  onResetHeight,
}: {
  html: string;
  fixedHeight: number | null;
  editable: boolean;
  pending: boolean;
  hasFixedHeight: boolean;
  onLiveHeight: (next: number | null) => void;
  onCommitHeight: (next: number) => void;
  onResetHeight: () => void;
}) {
  const frame = React.useRef<HTMLIFrameElement>(null);
  const box = React.useRef<HTMLDivElement>(null);
  const [page, setPage] = React.useState<string | null>(null);
  const { height: autoHeight, ready } = useFrameSizing(frame, 40, page);
  React.useLayoutEffect(() => setPage(cageFrameDocument(frameDocument(html, { theme: appTheme(box.current) }))), [html]);
  useFrameThemeSync(frame, box, page !== null);
  const displayHeight = fixedHeight ?? autoHeight;

  return (
    <>
      <div ref={box} className={`html-frame${ready ? " is-ready" : " is-pending"}`} style={{ height: displayHeight }}>
        {page !== null && <iframe ref={frame} title="HTML" sandbox="allow-scripts allow-forms" srcDoc={page} />}
      </div>
      {editable && html.trim() !== "" && (
        <FrameResizeHandle
          currentHeight={displayHeight}
          hasFixedHeight={hasFixedHeight}
          disabled={pending}
          onLiveHeight={onLiveHeight}
          onCommitHeight={onCommitHeight}
          onResetHeight={onResetHeight}
        />
      )}
    </>
  );
}
