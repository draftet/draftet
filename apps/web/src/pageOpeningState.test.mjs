import assert from "node:assert/strict";
import test from "node:test";
import { changePageOpeningMode, nextPageOpeningTarget } from "./pageOpeningState.mjs";

test("opens pages in side peek by default and advances the load request", () => {
  const first = nextPageOpeningTarget(null, "row-1");
  const second = nextPageOpeningTarget(first, "row-1");

  assert.deepEqual(first, { pageId: "row-1", mode: "side", requestId: 1 });
  assert.deepEqual(second, { pageId: "row-1", mode: "side", requestId: 2 });
});

test("supports opening a page directly in every explicit mode", () => {
  assert.equal(nextPageOpeningTarget(null, "row-1", "center").mode, "center");
  assert.equal(nextPageOpeningTarget(null, "row-1", "full").mode, "full");
});

test("changes presentation without creating another load request", () => {
  const target = nextPageOpeningTarget(null, "row-1");

  assert.deepEqual(changePageOpeningMode(target, "center"), {
    pageId: "row-1",
    mode: "center",
    requestId: 1,
  });
  assert.equal(changePageOpeningMode(null, "center"), null);
});
