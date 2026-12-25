import test from "node:test";
import assert from "node:assert/strict";
import { OwnEdits } from "./ownEdits.ts";

const op = (value, fieldId = "f") => ({ command: "setTableCell", args: { tableId: "t", rowId: "r", fieldId, value } });
const all = () => true;
const none = () => false;

test("an edit made on a view that doesn't show the last one yet is based on that one", () => {
  const edits = new OwnEdits();
  assert.equal(edits.next("r", "f", "A", "B", true, 0), "A");
  assert.equal(edits.next("r", "f", "A", "C", true, 60_000), "B");
  // The answer to an earlier edit says nothing about the later one.
  edits.settled([op("B")], none, 60_000);
  assert.equal(edits.next("r", "f", "A", "D", true, 60_001), "C");
});

test("after a refused edit the next is based on what's shown", () => {
  const edits = new OwnEdits();
  edits.next("r", "f", "10", "abc", true, 0);
  edits.settled([op("abc")], none, 100);
  assert.equal(edits.next("r", "f", "10", "20", false, 200), "10");
});

test("an edit that couldn't be stored was never made", () => {
  const edits = new OwnEdits();
  edits.next("r", "f", "A", "B", true, 0);
  edits.next("r", "f", "A", "C", true, 10);
  edits.cancel([op("C")]);
  assert.equal(edits.next("r", "f", "A", "D", true, 20), "B");
});

test("a value that came back later is what the person saw", () => {
  const edits = new OwnEdits();
  edits.next("r", "f", "A", "B", true, 0);
  edits.settled([op("B")], all, 100);
  assert.equal(edits.next("r", "f", "A", "C", false, 6_000), "A");
});

test("what others wrote is the base", () => {
  const edits = new OwnEdits();
  edits.next("r", "f", "A", "B", true, 0);
  assert.equal(edits.next("r", "f", "theirs", "C", true, 10), "theirs");
});

test("the answer to an edit isn't taken for a later one's with the same value", () => {
  const edits = new OwnEdits();
  edits.next("r", "f", "A", "B", true, 0);
  edits.next("r", "f", "B", "C", true, 1);
  edits.next("r", "f", "B", "B", true, 2);
  edits.settled([op("B")], none, 10);
  assert.equal(edits.next("r", "f", "B", "D", true, 20), "B");
});

test("one cell of a paste that conflicted leaves the others' as written", () => {
  const edits = new OwnEdits();
  edits.next("r", "f", "A", "B", true, 0);
  edits.next("r", "g", "A", "B", true, 0);
  edits.settled([op("B"), op("B", "g")], (cell) => cell === "r:f", 10);
  assert.equal(edits.next("r", "f", "A", "C", false, 20), "B");
  assert.equal(edits.next("r", "g", "A", "C", false, 20), "A");
});
