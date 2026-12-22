import type { Operation } from "protocol-js";

/**
 * One undoable piece of an action. A text step undoes or redoes the block's latest own text change
 * (its live document's undo group); an ops step submits prepared operations.
 */
export type UndoStep =
  | { kind: "text"; blockId: string }
  | { kind: "ops"; undo: Operation[]; redo: Operation[] };

/** Where the caret goes after undoing or redoing an entry. */
export type UndoFocus = { blockId: string; offset: number | "end" };

/**
 * One user action. Undo runs its steps in reverse, redo in order. Every local change to a block's
 * text is in exactly one entry, so each block's undo manager pops in step with this history.
 */
export type UndoEntry = {
  steps: UndoStep[];
  /** Null when nothing takes the caret (blocks moved or deleted together). */
  focusUndo: UndoFocus | null;
  focusRedo: UndoFocus | null;
};

type History = { undo: UndoEntry[]; redo: UndoEntry[] };

const MAX_ENTRIES = 200;
const histories = new Map<string, History>();

function history(pageId: string): History {
  let pageHistory = histories.get(pageId);
  if (!pageHistory) {
    pageHistory = { undo: [], redo: [] };
    histories.set(pageId, pageHistory);
  }
  return pageHistory;
}

/** Records a new action on the page; it clears what could be redone. */
export function recordUndo(pageId: string, entry: UndoEntry): void {
  const pageHistory = history(pageId);
  pageHistory.undo.push(entry);
  if (pageHistory.undo.length > MAX_ENTRIES) pageHistory.undo.shift();
  pageHistory.redo.length = 0;
}

/** Takes the entry to undo (or redo) and moves it to the other side. */
export function takeUndoEntry(pageId: string, direction: "undo" | "redo"): UndoEntry | undefined {
  const pageHistory = history(pageId);
  const [from, to] = direction === "undo" ? [pageHistory.undo, pageHistory.redo] : [pageHistory.redo, pageHistory.undo];
  const entry = from.pop();
  if (entry) to.push(entry);
  return entry;
}
