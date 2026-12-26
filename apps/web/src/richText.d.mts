import type { DOMParser, Node as ProseMirrorNode, Mark, Schema, Slice } from "prosemirror-model";
import type { Transaction } from "prosemirror-state";
import type { TextSpan } from "protocol-js";

/** The parts of a Loro text the binding uses. */
type LoroTextLike = {
  insert(index: number, content: string): void;
  delete(index: number, length: number): void;
  mark(range: { start: number; end: number }, key: string, value: unknown): void;
  unmark(range: { start: number; end: number }, key: string): void;
  sliceDelta(start: number, end: number): Array<{ insert?: string; attributes?: Record<string, unknown> }>;
};

type LoroDelta = Array<
  | { insert: string; attributes?: Record<string, unknown> }
  | { retain: number; attributes?: Record<string, unknown> }
  | { delete: number }
>;

export const schema: Schema<"doc" | "paragraph" | "text" | "mention", "link" | "bold" | "italic" | "underline" | "strike" | "code" | "color" | "highlight" | "comment">;
export const domParser: DOMParser;
export function safeHref(href: unknown): string | null;
export function markValue(mark: Mark): unknown;
export function inlineNodes(insert: string, attributes?: Record<string, unknown> | null): ProseMirrorNode[];
export function docFromSpans(spans: ReadonlyArray<TextSpan | { insert?: string; attributes?: Record<string, unknown> }>): ProseMirrorNode;
export function applyTransactionToLoro(text: LoroTextLike, tr: Transaction): void;
export function applyLoroDelta(tr: Transaction, delta: LoroDelta | ReadonlyArray<unknown>): Transaction;
export function sliceParagraphs(slice: Slice): TextSpan[][];
