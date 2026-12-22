import type { TextSpan } from "protocol-js";
import type { LoroDoc, UndoManager } from "text-crdt-js";
import wasmUrl from "loro-crdt/web/loro_wasm_bg.wasm?url";

type TextCrdt = typeof import("text-crdt-js");

/** A block's new text state with the text and spans rendered from it, for the local store. */
export type TextResult = {
  blockId: string;
  state: Uint8Array;
  text: string;
  spans: TextSpan[];
};

let loaded: Promise<TextCrdt> | undefined;
/** Set once loaded; live documents exist only after that, so their functions can use it directly. */
let crdtModule: TextCrdt;

/** Loads Loro on first use; pages render from cached spans until a block's text changes. */
export function textCrdt(): Promise<TextCrdt> {
  loaded ??= import("text-crdt-js").then(async (crdt) => {
    await crdt.loadTextCrdt(wasmUrl);
    crdtModule = crdt;
    return crdt;
  });
  return loaded;
}

/** The initial text of a block being created, for `set` args (`textState`) and the local store. */
export async function newBlockText(blockId: string, text: string | TextSpan[]): Promise<{ textState: string; result: TextResult }> {
  const crdt = await textCrdt();
  const doc = crdt.openText();
  if (typeof text === "string") crdt.setPlainText(doc, text);
  else crdt.insertSpans(doc, 0, text);
  doc.commit();
  const state = crdt.snapshot(doc);
  return { textState: crdt.toBase64(state), result: { blockId, state, ...crdt.render(doc) } };
}

/** Replaces a block's text by a diff, returning the `textUpdate` payload; `null` when unchanged. */
export async function editPlainText(
  blockId: string,
  state: Uint8Array | null,
  text: string,
): Promise<{ update: string; result: TextResult } | null> {
  const crdt = await textCrdt();
  const doc = crdt.openText(state);
  if (crdt.render(doc).text === text) return null;

  const before = crdt.version(doc);
  crdt.setPlainText(doc, text);
  return {
    update: crdt.toBase64(crdt.updateSince(doc, before)),
    result: { blockId, state: crdt.snapshot(doc), ...crdt.render(doc) },
  };
}

/** Applies a remote `textUpdate`, or returns `null` when it depends on changes this state lacks. */
export async function applyTextUpdate(blockId: string, state: Uint8Array, update: string): Promise<TextResult | null> {
  const crdt = await textCrdt();
  const doc = crdt.openText(state);
  if (doc.import(crdt.fromBase64(update)).pending) return null;
  return { blockId, state: crdt.snapshot(doc), ...crdt.render(doc) };
}

/** Merges a server text state into a local one that still has unsent changes. */
export async function mergeServerText(
  localState: Uint8Array | null,
  serverState: string,
): Promise<{ textState: string; text: string; textSpans: TextSpan[] }> {
  const crdt = await textCrdt();
  const doc = crdt.openText(localState);
  importAll(doc, crdt.fromBase64(serverState));
  const { text, spans } = crdt.render(doc);
  return { textState: crdt.toBase64(crdt.snapshot(doc)), text, textSpans: spans };
}

/**
 * A block's text document once its editor opened: edits go into `doc` right away and are sent as
 * `textUpdate`s in batches (`takeLiveEdit`); remote updates are imported into it. It stays open for
 * the session, keeping the block's undo history.
 */
export type LiveText = {
  doc: LoroDoc;
  undo: UndoManager;
  /** This document's own changes up to here have been handed out by `takeLiveEdit`. */
  sentCounter: number;
  /** The open editor's caret (UTF-16 offset), recorded with undo steps. */
  caret: number;
  /** The undo group local changes currently go into; see `beginLiveChange`. */
  group: { counter: number; caret: number } | null;
  /** Called when `doc` is replaced (`replaceLiveText`); an open editor binds to the new one. */
  replaced: Set<() => void>;
};

/** One local change to a block's text, undone in one step: the live document's undo group. */
export type TextChange = { blockId: string; caretBefore: number; caretAfter: number };

const liveTexts = new Map<string, Promise<LiveText>>();
const openedLiveTexts = new Map<string, LiveText>();

/** The block's live document, opened from `loadState` the first time. */
export function openLiveText(blockId: string, loadState: () => Promise<Uint8Array | null>): Promise<LiveText> {
  let live = liveTexts.get(blockId);
  if (!live) {
    live = Promise.all([textCrdt(), loadState()]).then(([crdt, state]) => {
      const doc = crdt.openText(state);
      const opened: LiveText = {
        doc,
        undo: crdt.createUndoManager(doc),
        sentCounter: crdt.ownCounter(doc),
        caret: 0,
        group: null,
        replaced: new Set(),
      };
      openedLiveTexts.set(blockId, opened);
      return opened;
    });
    liveTexts.set(blockId, live);
  }
  return live;
}

/** The block's live document if its editor opened one. */
export function liveText(blockId: string): LiveText | undefined {
  return openedLiveTexts.get(blockId);
}

/** The blocks with a live document open. */
export function openLiveTextIds(): string[] {
  return [...openedLiveTexts.keys()];
}

/** The edits made in the live document since the last call, as a `textUpdate`; `null` if none. */
export async function takeLiveEdit(blockId: string): Promise<{ update: string; result: TextResult } | null> {
  const live = openedLiveTexts.get(blockId);
  if (!live) return null;

  const crdt = await textCrdt();
  const own = crdt.ownUpdateSince(live.doc, live.sentCounter);
  if (!own) return null;

  live.sentCounter = own.counter;
  return {
    update: crdt.toBase64(own.update),
    result: { blockId, state: crdt.snapshot(live.doc), ...crdt.render(live.doc) },
  };
}

/** Imports a remote `textUpdate` into a live document; its editor follows through the document's events. */
export async function importIntoLiveText(live: LiveText, blockId: string, update: string): Promise<TextResult | null> {
  const crdt = await textCrdt();
  if (live.doc.import(crdt.fromBase64(update)).pending) return null;
  return { blockId, state: crdt.snapshot(live.doc), ...crdt.render(live.doc) };
}

/**
 * Imports a synced server state into a live document. Throws when the state can't be merged (it was
 * trimmed past what the document has), leaving the document as it was.
 */
export async function mergeIntoLiveText(
  live: LiveText,
  serverState: string,
): Promise<{ textState: string; text: string; textSpans: TextSpan[] }> {
  const crdt = await textCrdt();
  const merged = crdt.openText(crdt.snapshot(live.doc));
  importAll(merged, crdt.fromBase64(serverState));
  live.doc.import(crdt.fromBase64(serverState));
  const { text, spans } = crdt.render(live.doc);
  return { textState: crdt.toBase64(crdt.snapshot(live.doc)), text, textSpans: spans };
}

// A trimmed state imports only partly into a document missing the trimmed history; the rest stays
// pending. That's a failure to merge, not a merge.
function importAll(doc: LoroDoc, bytes: Uint8Array): void {
  if (doc.import(bytes).pending) throw new Error("The text can't merge with the server's: its history was trimmed");
}

/** Whether the live document has changes `takeLiveEdit` hasn't handed out yet. */
export function hasUnsentLiveChanges(live: LiveText): boolean {
  return live.group !== null || crdtModule.ownCounter(live.doc) > live.sentCounter;
}

/**
 * Replaces a live document by one opened from the server's state, as after an offline merge or
 * when the two can't merge anymore. The block's undo history starts over.
 */
export async function replaceLiveText(live: LiveText, serverState: Uint8Array): Promise<void> {
  const crdt = await textCrdt();
  const doc = crdt.openText(serverState);
  live.sentCounter = crdt.ownCounter(doc);
  live.doc = doc;
  live.undo = crdt.createUndoManager(doc);
  live.group = null;
  for (const listener of live.replaced) listener();
}

/** Local changes go into one undo group until `endLiveChange`; starting an open group does nothing. */
export function beginLiveChange(live: LiveText): void {
  if (live.group) return;
  live.undo.groupStart();
  live.group = { counter: crdtModule.ownCounter(live.doc), caret: live.caret };
}

/** Closes the block's undo group; the change, if the group changed anything. */
export function endLiveChange(blockId: string): TextChange | null {
  const live = openedLiveTexts.get(blockId);
  if (!live?.group) return null;

  live.doc.commit();
  live.undo.groupEnd();
  const changed = crdtModule.ownCounter(live.doc) > live.group.counter;
  const caretBefore = live.group.caret;
  live.group = null;
  return changed ? { blockId, caretBefore, caretAfter: live.caret } : null;
}

export function endAllLiveChanges(): TextChange[] {
  return [...openedLiveTexts.keys()].map(endLiveChange).filter((change): change is TextChange => change !== null);
}

/** Undoes or redoes the block's latest own change; the open editor follows through the document's events. */
export function undoLiveChange(blockId: string, direction: "undo" | "redo"): void {
  const live = openedLiveTexts.get(blockId);
  if (!live) return;
  if (direction === "undo") live.undo.undo();
  else live.undo.redo();
}

/** The live document's text as spans. */
export function liveSpans(live: LiveText): TextSpan[] {
  return crdtModule.render(live.doc).spans;
}

/** Inserts spans at `index` as one undoable change. */
export function insertLiveSpans(live: LiveText, index: number, spans: TextSpan[]): void {
  beginLiveChange(live);
  crdtModule.insertSpans(live.doc, index, spans);
  live.doc.commit();
}

/** Removes the text from `index` on as one undoable change, returning it as spans. */
export function cutLiveText(live: LiveText, index: number): TextSpan[] {
  const text = live.doc.getText("text");
  const tail = text.sliceDelta(index, text.length).flatMap((delta) =>
    delta.insert === undefined ? [] : [delta.attributes ? { insert: delta.insert, attributes: delta.attributes } : { insert: delta.insert }],
  );
  beginLiveChange(live);
  if (text.length > index) text.delete(index, text.length - index);
  live.doc.commit();
  return tail;
}

/** The text's length in UTF-16 units, the unit of offsets and carets. */
export function liveLength(live: LiveText): number {
  return live.doc.getText("text").length;
}

/** An offset as a base64 Loro cursor that stays with its character; `null` if the text has none. */
export function encodeLiveCursor(live: LiveText, offset: number): string | null {
  const cursor = crdtModule.encodeCursor(live.doc, offset);
  return cursor ? crdtModule.toBase64(cursor) : null;
}

/** Where a base64 Loro cursor is now in the live document's text; `null` if it isn't in it. */
export function liveCursorOffset(live: LiveText, encoded: string): number | null {
  return crdtModule.cursorOffset(live.doc, crdtModule.fromBase64(encoded));
}
