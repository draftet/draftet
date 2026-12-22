import React from "react";
import { firstGrapheme } from "../pageIcon.mjs";
import { appIcons } from "../icons";
import { historyService, type HistoryBlock, type HistoryEdit, type HistoryEntry } from "../services";
import { spanDiff } from "../wordDiff.mjs";
import { AppIcon } from "./AppIcon";
import { TextSpans } from "./RichText";
import { Modal } from "./overlays";

type PageHistoryProps = {
  pageId: string;
  pageTitle: string;
  /** The signed-in user, shown as "You". */
  actorId: string;
  canRestore: boolean;
  onClose: () => void;
  /** After a restore, so the page can sync the restored content. */
  onRestored: () => void;
};

export type PreviewBlock = HistoryBlock & { id: string; depth: number };

/**
 * The page's update list (who changed what, when) next to the page as it was after the selected
 * update, which can be restored.
 */
export function PageHistory({ pageId, pageTitle, actorId, canRestore, onClose, onRestored }: PageHistoryProps) {
  const [entries, setEntries] = React.useState<HistoryEntry[]>([]);
  const [hasMore, setHasMore] = React.useState(false);
  const [selectedId, setSelectedId] = React.useState<string | null>(null);
  const [preview, setPreview] = React.useState<PreviewBlock[] | null>(null);
  const [pending, setPending] = React.useState(true);
  const [error, setError] = React.useState<string | null>(null);

  const load = React.useCallback(async (before?: string) => {
    setPending(true);
    setError(null);
    try {
      const page = await historyService.entries(pageId, before);
      setEntries((current) => (before ? [...current, ...page.entries] : page.entries));
      setHasMore(page.hasMore);
      if (!before) setSelectedId(page.entries[0]?.id ?? null);
    } catch (reason) {
      setError(message(reason));
    } finally {
      setPending(false);
    }
  }, [pageId]);

  React.useEffect(() => {
    void load();
  }, [load]);

  React.useEffect(() => {
    if (!selectedId) return;
    let cancelled = false;
    setPreview(null);
    historyService.pageAt(pageId, selectedId).then(
      (blocks) => {
        if (!cancelled) setPreview(withDepth(pageId, blocks));
      },
      (reason) => {
        if (!cancelled) setError(message(reason));
      },
    );
    return () => {
      cancelled = true;
    };
  }, [pageId, selectedId]);


  const selected = entries.find((entry) => entry.id === selectedId) ?? null;
  // The newest entry is how the page is now; restoring it changes nothing.
  const isCurrent = selected !== null && selected.id === entries[0]?.id;

  async function restore() {
    if (!selected) return;
    setPending(true);
    setError(null);
    try {
      await historyService.restore(pageId, selected.id);
      onRestored();
      onClose();
    } catch (reason) {
      setError(message(reason));
      setPending(false);
    }
  }

  return <Modal backdropClassName="history-backdrop" className="history-modal" aria-label="Page history" onClose={onClose}>
        <div className="history-preview">
          {preview ? (
            <HistoryPreview blocks={preview} edited={new Set(selected?.edits.map((edit) => edit.blockId))} />
          ) : (
            <p className="history-empty">{selectedId ? "Loading this version…" : "No updates yet."}</p>
          )}
        </div>
        <aside className="history-list">
          <header className="history-header">
            <strong>Updates</strong>
            <button className="history-close" type="button" aria-label="Close" onClick={onClose}>
              <AppIcon icon={appIcons.close} size={18} />
            </button>
          </header>
          {error && <p className="error">{error}</p>}
          <ol className="history-entries">
            {entries.map((entry) => (
              <li key={entry.id}>
                <div
                  role="button"
                  tabIndex={0}
                  className="history-entry"
                  data-selected={entry.id === selectedId}
                  onClick={() => setSelectedId(entry.id)}
                  onKeyDown={(event) => {
                    if (event.key === "Enter" || event.key === " ") setSelectedId(entry.id);
                  }}
                >
                  <span className="history-avatar" aria-hidden="true">
                    {firstGrapheme((entry.actor?.name ?? "?").trim()).toUpperCase()}
                  </span>
                  <div className="history-entry-main">
                    <div className="history-entry-head">
                      <span>
                        {entry.actor?.id === actorId ? "You" : entry.actor?.name ?? "Someone"} edited <strong>{pageTitle || "Untitled"}</strong>
                      </span>
                      <AppIcon icon={appIcons.clock} size={15} />
                    </div>
                    <time dateTime={entry.endedAt} title={new Date(entry.endedAt).toLocaleString()}>{relativeTime(entry.endedAt)}</time>
                    <EntryChanges edits={entry.edits} />
                  </div>
                </div>
              </li>
            ))}
          </ol>
          {hasMore && (
            <button className="history-more" type="button" disabled={pending} onClick={() => void load(entries[entries.length - 1]?.endedAt)}>
              Show older updates
            </button>
          )}
          {canRestore && selected && !isCurrent && (
            <footer className="history-footer">
              <button className="primary" type="button" disabled={pending} onClick={() => void restore()}>
                Restore this version
              </button>
            </footer>
          )}
        </aside>
      </Modal>;
}

/** The page as it was, read-only: blocks in order and indented, the selected update's blocks marked. */
function HistoryPreview({ blocks, edited }: { blocks: PreviewBlock[]; edited: Set<string> }) {
  const [title, ...content] = blocks;
  let number = 0;

  return (
    <div className="history-page">
      <h1 className="history-title" data-edited={edited.has(title.id)}>
        {title.text ? <TextSpans spans={title.textSpans} /> : "Untitled"}
      </h1>
      {content.map((block) => {
        number = block.type === "numbered_list" ? number + 1 : 0;
        return (
          <div
            key={block.id}
            className="history-block"
            data-type={block.type}
            data-edited={edited.has(block.id)}
            style={{ "--block-depth": block.depth } as React.CSSProperties}
          >
            {block.type === "divider" ? (
              <hr />
            ) : (
              <>
                <BlockMarker block={block} number={number} />
                <div className={`block-input rich-text ${block.type}`}>
                  {block.type === "page" ? (
                    <span className="history-page-link">{block.text || "Untitled"}</span>
                  ) : (
                    <TextSpans spans={block.textSpans} />
                  )}
                </div>
              </>
            )}
          </div>
        );
      })}
    </div>
  );
}

export function BlockMarker({ block, number }: { block: PreviewBlock; number: number }) {
  switch (block.type) {
    case "bullet_list":
      return <span className="history-marker">•</span>;
    case "numbered_list":
      return <span className="history-marker">{number}.</span>;
    case "todo":
      return <input className="history-marker" type="checkbox" checked={block.properties.checked === true} readOnly tabIndex={-1} />;
    case "page":
      return <AppIcon icon={appIcons.page} size={16} />;
    default:
      return null;
  }
}

/**
 * An entry's changed blocks as they read, with the changes marked in place: new text and blocks
 * highlighted, removed text struck through. Changes that don't show in the text (moves) are summed up.
 */
function EntryChanges({ edits }: { edits: HistoryEdit[] }) {
  const shown = edits.filter((edit) => visibleChange(edit));
  if (shown.length === 0) return <p className="history-change-note">Moved blocks</p>;

  return (
    <div className="history-changes">
      {shown.map((edit) => (
        <ChangedBlock key={edit.blockId} edit={edit} />
      ))}
    </div>
  );
}

function ChangedBlock({ edit }: { edit: HistoryEdit }) {
  const block = edit.kind === "deleted" ? edit.before ?? edit.after : edit.after;
  const whole = edit.kind === "created" ? "added" : edit.kind === "deleted" ? "removed" : null;

  return (
    <div className="history-change" data-type={block.type} data-diff={whole ?? undefined}>
      {whole || !edit.before ? (
        <TextSpans spans={block.textSpans} />
      ) : (
        spanDiff(edit.before.textSpans, edit.after.textSpans).map((run, index) =>
          run.kind === "same" ? (
            <TextSpans key={index} spans={run.spans} />
          ) : (
            <span key={index} className="history-diff" data-diff={run.kind}>
              <TextSpans spans={run.spans} />
            </span>
          ),
        )
      )}
    </div>
  );
}

// Changes worth reading: new or deleted blocks with content, and changed text or type.
function visibleChange(edit: HistoryEdit): boolean {
  if (edit.kind === "created") return edit.after.text !== "" || edit.after.type === "divider";
  if (edit.kind === "deleted") return (edit.before?.text ?? "") !== "";
  return JSON.stringify(edit.before?.textSpans) !== JSON.stringify(edit.after.textSpans) || edit.before?.type !== edit.after.type;
}

// Depth from the parent chain; the server sends the blocks in page order.
export function withDepth(pageId: string, blocks: Array<HistoryBlock & { id: string }>): PreviewBlock[] {
  const depth = new Map<string, number>([[pageId, -1]]);
  return blocks.map((block) => {
    const value = block.id === pageId ? -1 : (depth.get(block.parentId ?? "") ?? -1) + 1;
    depth.set(block.id, value);
    return { ...block, depth: Math.max(value, 0) };
  });
}

/** "Just now", "5 minutes ago", "2 hours ago", then the date. */
export function relativeTime(iso: string): string {
  const time = new Date(iso);
  const minutes = Math.floor((Date.now() - time.getTime()) / 60_000);
  if (minutes < 1) return "Just now";
  if (minutes < 60) return `${minutes} ${minutes === 1 ? "minute" : "minutes"} ago`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `${hours} ${hours === 1 ? "hour" : "hours"} ago`;
  const sameYear = time.getFullYear() === new Date().getFullYear();
  return time.toLocaleDateString(undefined, sameYear ? { month: "short", day: "numeric" } : { month: "short", day: "numeric", year: "numeric" });
}

function message(reason: unknown): string {
  return reason instanceof Error ? reason.message : "Something went wrong";
}
