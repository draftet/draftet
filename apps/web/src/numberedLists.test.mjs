import test from "node:test";
import assert from "node:assert/strict";
import { numberedListPosition, numberedListPositions } from "./numberedLists.ts";

/** By the definition: walks back from the item. */
function walkedBack(rows, blocksById, index) {
  const { depth } = rows[index];
  let position = 1;
  for (let i = index - 1; i >= 0; i--) {
    if (rows[i].depth > depth) continue;
    if (rows[i].depth < depth || blocksById[rows[i].id]?.type !== "numbered_list") break;
    position++;
  }
  return position;
}

function page(items) {
  const rows = items.map(([depth], index) => ({ id: `b${index}`, depth }));
  const blocksById = Object.fromEntries(items.map(([, type], index) => [`b${index}`, { type }]));
  return { rows, blocksById };
}

test("numbered items count on past deeper rows and start again after another block or a shallower row", () => {
  const n = "numbered_list";
  const { rows, blocksById } = page([[0, n], [1, n], [1, n], [0, n], [1, n], [1, "paragraph"], [1, n], [0, "paragraph"], [0, n]]);
  const positions = numberedListPositions(rows, blocksById);
  assert.deepEqual(rows.map(({ id }) => positions.get(id) ?? null), [1, 1, 2, 2, 1, null, 1, null, 1]);
});

test("numbers match walking back from each item, on any tree", () => {
  let seed = 7;
  const random = (below) => (seed = (seed * 48271) % 2147483647) % below;
  for (let round = 0; round < 300; round += 1) {
    let depth = 0;
    const items = Array.from({ length: 40 }, () => {
      depth = Math.max(0, Math.min(5, depth + random(3) - 1 - (random(6) === 0 ? 2 : 0)));
      return [depth, random(4) === 0 ? "paragraph" : "numbered_list"];
    });
    const { rows, blocksById } = page(items);
    rows.forEach((row, index) => {
      if (blocksById[row.id].type === "numbered_list") {
        assert.equal(numberedListPosition(rows, blocksById, row.id), walkedBack(rows, blocksById, index));
      }
    });
  }
});

test("a block turned into a numbered item renumbers those after it", () => {
  const { rows, blocksById } = page([[0, "numbered_list"], [0, "paragraph"], [0, "numbered_list"]]);
  assert.equal(numberedListPosition(rows, blocksById, "b2"), 1);
  assert.equal(numberedListPosition(rows, { ...blocksById, b1: { type: "numbered_list" } }, "b2"), 3);
});
