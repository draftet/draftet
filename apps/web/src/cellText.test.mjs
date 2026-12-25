import test from "node:test";
import assert from "node:assert/strict";
import { cellText } from "./cellText.mjs";

test("shows a cell's value as text", () => {
  assert.equal(cellText("text", "Hello"), "Hello");
  assert.equal(cellText("text", null), "");
  assert.equal(cellText("boolean", false), "Unchecked");
  assert.equal(cellText("select", "a", { a: "Done" }), "Done");
  assert.equal(cellText("select", "b", { a: "Done" }), "A deleted option");
  assert.equal(cellText("multi_select", ["a", "b"], { a: "Red" }), "Red, a deleted option");
  assert.equal(cellText("person", ["u1", "u2"]), "2 people");
  assert.equal(cellText("person", ["u1"], { u1: "Ada" }), "Ada");
});
