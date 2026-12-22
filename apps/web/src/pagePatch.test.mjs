import assert from "node:assert/strict";
import test from "node:test";
import { patchPage } from "./pagePatch.mjs";

const block = (id, text = id) => ({ id, workspaceId: "w", spaceId: "s", type: "text", alive: true, parentId: "p", children: [], properties: {}, text, textSpans: [] });
const page = { workspace: { id: "w", name: "W", slug: "w" }, actor: { id: "u", name: "U", email: "u@x" }, root: { ...block("p"), type: "page", parentId: null }, blocks: [block("a"), block("b")] };

test("replaces changed blocks, adds new ones, drops removed ones, keeps the rest as they were", () => {
  const next = patchPage(page, { root: null, blocks: [block("a", "edited"), block("c")], removed: ["b"] });
  assert.deepEqual(next.blocks.map((entry) => [entry.id, entry.text]), [["a", "edited"], ["c", "c"]]);
  assert.equal(next.root, page.root);

  const again = patchPage(next, { root: null, blocks: [block("c", "new")], removed: [] });
  assert.equal(again.blocks[0], next.blocks[0]);
});

test("returns the page itself when the change isn't in it", () => {
  assert.equal(patchPage(page, { root: null, blocks: [], removed: ["elsewhere"] }), page);
});
