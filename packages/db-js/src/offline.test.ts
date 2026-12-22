import test from "node:test";
import assert from "node:assert/strict";
import type { Operation } from "protocol-js";
import { blockContent, changedBlockIds, offlineMerges, splitPageOperations, writesContent, type BlockContent, type StoredBlock } from "./index.js";

test("page edits are split from table and sidebar operations", () => {
  const text: Operation = { command: "textUpdate", pointer: { table: "block", id: "a" }, path: [], args: { update: "" } };
  const sidebar = { command: "pageOpened", pointer: { table: "sidebar", id: "w" }, path: [], args: {} } as unknown as Operation;

  assert.deepEqual(splitPageOperations([text, sidebar]), { page: [text], other: [sidebar] });
});

test("moves, order and deletes don't write content; text, properties and cells do", () => {
  const op = (command: string, args: Record<string, unknown> = {}) =>
    ({ command, pointer: { table: "block", id: "a" }, path: [], args }) as unknown as Operation;

  assert.equal(writesContent([op("listRemove", { id: "b" }), op("update", { parent_id: null }), op("sidebarMoveItem", { itemId: "i", rank: "a" })]), false);
  assert.equal(writesContent([op("update", { alive: false }), op("reorderTableRow"), op("pageOpened")]), false);
  assert.equal(writesContent([op("listAfter"), op("textUpdate", { update: "" })]), true);
  assert.equal(writesContent([op("update", { properties: { checked: true } })]), true);
  assert.equal(writesContent([op("set", { type: "text" }), op("insertChildrenAfter")]), true);
  assert.equal(writesContent([op("setTableCell")]), true);
});

test("changed blocks are the ones whose content differs, and text updates' blocks", () => {
  const a = block({ id: "a" });
  const b = block({ id: "b" });
  const text: Operation = { command: "textUpdate", pointer: { table: "block", id: "b" }, path: [], args: { update: "" } };

  assert.deepEqual(
    changedBlockIds([a, b], [{ ...a, properties: { checked: true } }, b, block({ id: "c" })], [text]).sort(),
    ["a", "b", "c"],
  );
});

test("one merge per page, parent pages first, with created pages in their parent's too", () => {
  const root = block({ id: "root", type: "page", children: ["a", "child"] });
  const a = block({ id: "a", parentId: "root", textSpans: [{ insert: "new" }] });
  const child = block({ id: "child", type: "page", parentId: "root", children: ["c"] });
  const c = block({ id: "c", parentId: "child" });
  const bases = new Map<string, BlockContent | null>([
    ["c", null],
    ["child", null],
    ["a", blockContent({ ...a, textSpans: [{ insert: "old" }] })],
    ["root", blockContent({ ...root, children: ["a"] })],
  ]);

  const merges = offlineMerges([c, child, a, root], bases);

  assert.deepEqual(merges.map((merge) => merge.pageId), ["root", "child"]);
  assert.deepEqual(Object.keys(merges[0].result).sort(), ["a", "child", "root"]);
  assert.deepEqual(merges[0].result.child.children, []);
  assert.deepEqual(merges[0].base.a.textSpans, [{ insert: "old" }]);
  assert.equal(merges[0].base.child, undefined);
  assert.deepEqual(Object.keys(merges[1].result).sort(), ["c", "child"]);
  assert.deepEqual(merges[1].result.child.children, ["c"]);
  assert.deepEqual(Object.keys(merges[1].base), []);
});

function block(attrs: Partial<StoredBlock> & Pick<StoredBlock, "id">): StoredBlock {
  return {
    workspaceId: "workspace-1",
    spaceId: "space-1",
    type: "text",
    alive: true,
    parentId: null,
    children: [],
    properties: {},
    text: "",
    textSpans: [],
    ...attrs,
  };
}
