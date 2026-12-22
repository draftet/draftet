import initWasm from "loro-crdt/web/loro_wasm.js";
import { Cursor, LoroDoc, UndoManager, type LoroText, type VersionVector } from "loro-crdt/web";
import type { TextSpan } from "protocol-js";

export type { LoroDoc, UndoManager, VersionVector };

export type RenderedText = {
  text: string;
  spans: TextSpan[];
};

/** Formatting styles. Must match `STYLES` in `backend/native/text_crdt_nif`. */
export const STYLES = {
  bold: { expand: "after" },
  italic: { expand: "after" },
  underline: { expand: "after" },
  strike: { expand: "after" },
  code: { expand: "none" },
  color: { expand: "after" },
  highlight: { expand: "after" },
  link: { expand: "none" },
  mention: { expand: "none" },
  comment: { expand: "none" },
} as const;

const TEXT = "text";
const OBJECT_REPLACEMENT = "\uFFFC";

let loading: Promise<void> | undefined;

/**
 * Loads the WebAssembly module once; call it before anything else. `wasm` is the module's URL or
 * bytes, for bundlers that move it (`loro-crdt/web/loro_wasm_bg.wasm`) and for tests.
 */
export function loadTextCrdt(wasm?: BufferSource | URL | string): Promise<void> {
  if (!loading) {
    loading = initWasm(wasm === undefined ? undefined : { module_or_path: wasm }).then(() => undefined);
  }
  return loading;
}

/** Opens a block's text document. Every call gets a new random peer id. */
export function openText(state?: Uint8Array | null): LoroDoc {
  const doc = new LoroDoc();
  doc.configTextStyle(STYLES);
  if (state) doc.import(state);
  return doc;
}

/** Replaces the text by diffing against the current content, so concurrent edits still merge. */
export function setPlainText(doc: LoroDoc, text: string): void {
  doc.getText(TEXT).update(text);
  doc.commit();
}

export function version(doc: LoroDoc): VersionVector {
  return doc.oplogVersion();
}

export function snapshot(doc: LoroDoc): Uint8Array {
  return doc.export({ mode: "snapshot" });
}

/** Every change made after `from`. */
export function updateSince(doc: LoroDoc, from: VersionVector): Uint8Array {
  return doc.export({ mode: "update", from });
}

/** How many changes this document's own peer has made; see `ownUpdateSince`. */
export function ownCounter(doc: LoroDoc): number {
  return doc.oplogVersion().get(doc.peerIdStr) ?? 0;
}

/**
 * The changes this document's own peer made from `counter` on, without anything imported from
 * others, and the counter to continue from. `null` when there are none.
 */
export function ownUpdateSince(doc: LoroDoc, counter: number): { update: Uint8Array; counter: number } | null {
  doc.commit();
  const end = ownCounter(doc);
  if (end <= counter) return null;
  const update = doc.export({ mode: "updates-in-range", spans: [{ id: { peer: doc.peerIdStr, counter }, len: end - counter }] });
  return { update, counter: end };
}

/**
 * Undo and redo of this document's own changes; edits by others are never undone. Nothing merges
 * by time: callers group changes with `groupStart()` / `groupEnd()`, one undo step per group.
 */
export function createUndoManager(doc: LoroDoc): UndoManager {
  return new UndoManager(doc, { mergeInterval: 0, maxUndoSteps: 500 });
}

/**
 * Inserts formatted spans at `index`. The inserted text carries exactly the spans' formatting:
 * marks that would expand into it from its neighbours are removed.
 */
export function insertSpans(doc: LoroDoc, index: number, spans: TextSpan[]): void {
  const text = doc.getText(TEXT);
  let position = index;
  for (const span of spans) {
    if (!span.insert) continue;
    text.insert(position, span.insert);
    const end = position + span.insert.length;
    matchStyles(text, position, end, span.attributes);
    position = end;
  }
}

/**
 * Makes the text equal `spans` with the smallest change: a diff of the characters, then formatting
 * only where it differs. Unchanged characters keep their identity, so edits elsewhere still merge.
 */
export function putSpans(doc: LoroDoc, spans: TextSpan[]): void {
  const text = doc.getText(TEXT);
  text.update(spans.map((span) => span.insert).join(""));
  let position = 0;
  for (const span of spans) {
    const end = position + span.insert.length;
    matchStyles(text, position, end, span.attributes);
    position = end;
  }
  doc.commit();
}

// Gives `start..end` exactly the `wanted` styles, overriding what neighbouring marks expanded into it.
function matchStyles(text: LoroText, start: number, end: number, wanted: TextSpan["attributes"]): void {
  if (end <= start) return;
  for (const key of Object.keys(STYLES)) {
    const want = wanted?.[key] ?? null;
    for (const segment of text.sliceDelta(start, end)) {
      if (JSON.stringify(segment.attributes?.[key] ?? null) !== JSON.stringify(want)) {
        if (want === null) text.unmark({ start, end }, key);
        else text.mark({ start, end }, key, want);
        break;
      }
    }
  }
}

/**
 * A position in the text that stays with its characters while others edit, encoded for sending
 * (Loro `Cursor`). `null` when the text has no position to anchor to.
 */
export function encodeCursor(doc: LoroDoc, offset: number): Uint8Array | null {
  return doc.getText(TEXT).getCursor(offset, -1)?.encode() ?? null;
}

/** The current offset of an encoded cursor; `null` when it doesn't belong to this text. */
export function cursorOffset(doc: LoroDoc, encoded: Uint8Array): number | null {
  try {
    return doc.getCursorPos(Cursor.decode(encoded))?.offset ?? null;
  } catch {
    return null;
  }
}

/** Plain text and spans, as the server renders them into `blocks.text` and `blocks.text_spans`. */
export function render(doc: LoroDoc): RenderedText {
  let text = "";
  const spans: TextSpan[] = [];

  for (const delta of doc.getText(TEXT).toDelta()) {
    if (delta.insert === undefined) continue;

    const attributes = Object.fromEntries(
      Object.entries(delta.attributes ?? {}).filter(([, value]) => value !== null && value !== undefined),
    );
    const label = mentionLabel(attributes.mention);
    text += label === null
      ? delta.insert.replaceAll(OBJECT_REPLACEMENT, "")
      : label.repeat(Array.from(delta.insert).length);
    const previous = spans.at(-1);
    if (previous && sameAttributes(previous.attributes ?? {}, attributes)) {
      previous.insert += delta.insert;
    } else {
      spans.push(Object.keys(attributes).length === 0 ? { insert: delta.insert } : { insert: delta.insert, attributes });
    }
  }

  return { text, spans };
}

// Removed marks leave `null` attributes that split spans; spans are merged once those are dropped.
function sameAttributes(a: Record<string, unknown>, b: Record<string, unknown>): boolean {
  const keys = Object.keys(a);
  return keys.length === Object.keys(b).length && keys.every((key) => JSON.stringify(a[key]) === JSON.stringify(b[key]));
}

function mentionLabel(mention: unknown): string | null {
  if (typeof mention !== "object" || mention === null || !("label" in mention)) return null;
  return typeof mention.label === "string" ? mention.label : null;
}

export function toBase64(bytes: Uint8Array): string {
  let binary = "";
  for (let index = 0; index < bytes.length; index += 0x8000) {
    binary += String.fromCharCode(...bytes.subarray(index, index + 0x8000));
  }
  return btoa(binary);
}

export function fromBase64(encoded: string): Uint8Array {
  return Uint8Array.from(atob(encoded), (char) => char.charCodeAt(0));
}
