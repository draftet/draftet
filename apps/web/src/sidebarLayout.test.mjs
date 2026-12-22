import assert from "node:assert/strict";
import test from "node:test";
import { moveKeys, orderedKeys, sectionKey, toggleHidden, visibleKeys, withOrder } from "./sidebarLayout.mjs";

const keys = ["private", "space:a", "space:b", "shared", "recent", "tasks", "inbox", "agents", "favorites"];

test("without a layout, sections come in the default order", () => {
  assert.deepEqual(orderedKeys(keys, null), ["inbox", "tasks", "agents", "favorites", "private", "space:a", "space:b", "shared", "recent"]);
});

test("the layout's order wins; sections it doesn't know take their default place", () => {
  const layout = { order: ["recent", "space:b", "tasks", "favorites", "private"], hidden: [] };
  // inbox goes first, agents follows tasks, space:a follows private, shared follows space:b.
  assert.deepEqual(orderedKeys([...keys], layout), ["inbox", "recent", "space:b", "shared", "tasks", "agents", "favorites", "private", "space:a"]);
});

test("keys of sections that are gone are skipped, hidden ones aren't shown", () => {
  const layout = { order: ["space:gone", "recent", "tasks"], hidden: ["agents", "space:gone"] };
  assert.deepEqual(visibleKeys(["tasks", "agents", "recent"], layout), ["recent", "tasks"]);
});

test("moving, hiding and saving the order keep keys of sections not shown now", () => {
  assert.deepEqual(moveKeys(["a", "b", "c", "d"], ["d"], "b", "before"), ["a", "d", "b", "c"]);
  assert.deepEqual(moveKeys(["a", "b", "c"], ["a"], "c", "after"), ["b", "c", "a"]);
  const layout = { order: ["space:gone", "tasks"], hidden: ["space:gone"] };
  assert.deepEqual(withOrder(layout, ["recent", "tasks"]), { order: ["recent", "tasks", "space:gone"], hidden: ["space:gone"] });
  assert.deepEqual(toggleHidden(layout, "tasks", true).hidden, ["space:gone", "tasks"]);
  assert.deepEqual(toggleHidden(layout, "space:gone", false).hidden, []);
});

test("section keys", () => {
  assert.equal(sectionKey({ kind: "space", spaceId: "s1" }), "space:s1");
  assert.equal(sectionKey({ kind: "favorites" }), "favorites");
});
