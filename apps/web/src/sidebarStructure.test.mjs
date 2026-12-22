import assert from "node:assert/strict";
import test from "node:test";
import { patchStructure, withSpaceRoots } from "./sidebarStructure.mjs";

const page = (id, attrs = {}) => ({
  id, workspaceId: "w", spaceId: "s", type: "page", alive: true, parentId: "root",
  children: [], properties: {}, text: id, textSpans: [], ...attrs,
});

test("keeps the tree itself when nothing the sidebar shows changed", () => {
  const current = [page("a"), page("b")];
  assert.equal(patchStructure(current, ["a"], [page("a", { updatedAt: "later" })]), current);
});

test("replaces changed pages, adds new ones and drops those gone", () => {
  const current = [page("a"), page("b")];
  const blocks = patchStructure(current, ["a", "b", "c"], [page("a", { text: "Renamed" }), page("c")]);
  assert.deepEqual(blocks.map((block) => [block.id, block.text]), [["a", "Renamed"], ["c", "c"]]);
});

test("a space lists its top-level pages: the server's order, new ones after, gone ones left out", () => {
  const item = (pageBlockId) => ({ id: `space:s:${pageBlockId}`, sectionId: "space:s", pageBlockId, rank: "a", addedAt: "", updatedAt: "" });
  const section = { id: "space:s", workspaceId: "w", userId: "u", kind: "space", spaceId: "s", title: "S", rank: "b0", collapsed: false, updatedAt: "", items: [item("b"), item("gone"), item("a")] };
  const blocks = [page("a", { parentId: null }), page("b", { parentId: null }), page("new", { parentId: null }), page("child")];
  const [result] = withSpaceRoots([section], blocks);
  assert.deepEqual(result.items.map((entry) => entry.pageBlockId), ["b", "a", "new"]);
});
