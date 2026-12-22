import assert from "node:assert/strict";
import test from "node:test";
import { beforeFieldIdForDrop } from "./tableColumnOrdering.mjs";

test("calculates column insertion targets from the visible field order", () => {
  const fields = ["title", "price", "status", "created"];
  assert.equal(beforeFieldIdForDrop(fields, "created", "price", "before"), "price");
  assert.equal(beforeFieldIdForDrop(fields, "title", "status", "after"), "created");
  assert.equal(beforeFieldIdForDrop(fields, "price", "created", "after"), null);
});

test("ignores self and unknown column targets", () => {
  assert.equal(beforeFieldIdForDrop(["a", "b"], "a", "a", "before"), undefined);
  assert.equal(beforeFieldIdForDrop(["a", "b"], "a", "missing", "after"), undefined);
});
