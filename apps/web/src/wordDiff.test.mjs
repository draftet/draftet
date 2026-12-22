import assert from "node:assert/strict";
import test from "node:test";
import { spanDiff } from "./wordDiff.mjs";

const plain = (text) => [{ insert: text }];

test("a replaced word shows as removed and added between unchanged text", () => {
  assert.deepEqual(spanDiff(plain("Meeting on Monday at 10"), plain("Meeting on Friday at 10")), [
    { kind: "same", spans: plain("Meeting on ") },
    { kind: "removed", spans: plain("Monday") },
    { kind: "added", spans: plain("Friday") },
    { kind: "same", spans: plain(" at 10") },
  ]);
});

test("added and removed text at the ends", () => {
  assert.deepEqual(spanDiff([], plain("New text")), [{ kind: "added", spans: plain("New text") }]);
  assert.deepEqual(spanDiff(plain("Old text"), []), [{ kind: "removed", spans: plain("Old text") }]);
  assert.deepEqual(spanDiff(plain("Same"), plain("Same")), [{ kind: "same", spans: plain("Same") }]);
});

test("formatted text keeps its formatting in each run", () => {
  const before = [{ insert: "Meeting on " }, { insert: "Monday", attributes: { bold: true } }];
  const after = [{ insert: "Meeting on " }, { insert: "Friday", attributes: { bold: true } }, { insert: " at 10" }];

  assert.deepEqual(spanDiff(before, after), [
    { kind: "same", spans: [{ insert: "Meeting on " }] },
    { kind: "removed", spans: [{ insert: "Monday", attributes: { bold: true } }] },
    { kind: "added", spans: [{ insert: "Friday", attributes: { bold: true } }, { insert: " at 10" }] },
  ]);
});

test("very long rewrites show as one replacement", () => {
  const before = plain(Array.from({ length: 600 }, (_, index) => `a${index}`).join(" "));
  const after = plain(Array.from({ length: 600 }, (_, index) => `b${index}`).join(" "));
  assert.deepEqual(spanDiff(before, after), [
    { kind: "removed", spans: before },
    { kind: "added", spans: after },
  ]);
});
