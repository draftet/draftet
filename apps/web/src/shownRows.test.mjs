import assert from "node:assert/strict";
import { test } from "node:test";
import { FIRST_ROWS, moreRows, rowsWithFocus } from "./shownRows.mjs";

const rows = Array.from({ length: 1000 }, (_, index) => ({ id: `b${index}` }));

test("adds rows until all are shown, and then keeps showing all", () => {
  let count = FIRST_ROWS;
  let steps = 0;
  while (count !== Infinity) {
    const next = moreRows(count, rows.length);
    assert.ok(next > count);
    count = next;
    assert.ok(++steps < 100);
  }
  assert.equal(moreRows(Infinity, rows.length), Infinity);
});

test("a short page is all shown after the first rows", () => {
  assert.equal(moreRows(FIRST_ROWS, 5), Infinity);
  assert.equal(moreRows(FIRST_ROWS, 0), Infinity);
});

test("shows up to the focused block", () => {
  assert.equal(rowsWithFocus(100, rows, "b500"), 501);
  assert.equal(rowsWithFocus(100, rows, "b20"), 100);
  assert.equal(rowsWithFocus(100, rows, "gone"), 100);
  assert.equal(rowsWithFocus(100, rows, null), 100);
  assert.equal(rowsWithFocus(Infinity, rows, "b500"), Infinity);
});
