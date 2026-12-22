import type { TextSpan } from "protocol-js";

export type SpanDiffRun = { kind: "same" | "removed" | "added"; spans: TextSpan[] };

export function spanDiff(before: TextSpan[] | null | undefined, after: TextSpan[] | null | undefined): SpanDiffRun[];
