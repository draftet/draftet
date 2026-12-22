import assert from "node:assert/strict";
import test from "node:test";

import {
  relationSelectValue,
  relationTargetIdsFromSelection,
  shouldShowEmptyRelationOption,
} from "./relationSelect.mjs";

test("a single relation starts empty so choosing the first row creates an edge", () => {
  assert.equal(shouldShowEmptyRelationOption("one"), true);
});

test("a multiple relation does not need a synthetic empty row", () => {
  assert.equal(shouldShowEmptyRelationOption("many"), false);
});

test("an empty single relation controls the select with the empty option", () => {
  assert.equal(relationSelectValue("one", []), "");
  assert.equal(relationSelectValue("one", ["product-1"]), "product-1");
  assert.deepEqual(relationSelectValue("many", ["product-1", "product-2"]), [
    "product-1",
    "product-2",
  ]);
});

test("clearing a single relation removes the placeholder from the submitted targets", () => {
  assert.deepEqual(relationTargetIdsFromSelection([""]), []);
  assert.deepEqual(relationTargetIdsFromSelection(["product-1"]), ["product-1"]);
});
