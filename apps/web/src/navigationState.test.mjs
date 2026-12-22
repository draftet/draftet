import assert from "node:assert/strict";
import test from "node:test";
import { pageIdFromRoute, shouldShowPageLoading } from "./navigationState.mjs";

test("keeps the tasks route independent of the last loaded page", () => {
  assert.equal(shouldShowPageLoading("/tasks", "p1"), false);
});

test("does not render p1 while p2 is loading after leaving tasks", () => {
  assert.equal(shouldShowPageLoading("/p/p2", "p1"), true);
  assert.equal(shouldShowPageLoading("/p/p2", "p2"), false);
});

test("reads encoded page ids from page routes", () => {
  assert.equal(pageIdFromRoute("/p/page%201"), "page 1");
  assert.equal(pageIdFromRoute("/tasks"), null);
});
