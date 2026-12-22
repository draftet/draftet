import assert from "node:assert/strict";
import test from "node:test";
import { beforeRowIdForDrop } from "./tableRowOrdering.mjs";

test("calculates row insertion targets after removing the dragged row", () => {
  const rows = ["a", "b", "c", "d"];
  assert.equal(beforeRowIdForDrop(rows, "d", "b", "before"), "b");
  assert.equal(beforeRowIdForDrop(rows, "a", "c", "after"), "d");
  assert.equal(beforeRowIdForDrop(rows, "b", "d", "after"), null);
});

test("ignores self and unknown drop targets", () => {
  assert.equal(beforeRowIdForDrop(["a", "b"], "a", "a", "before"), undefined);
  assert.equal(beforeRowIdForDrop(["a", "b"], "a", "missing", "after"), undefined);
});
