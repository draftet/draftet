import assert from "node:assert/strict";
import test from "node:test";

import { buildCreateInverseRelationOperations } from "./relationOperations.mjs";

test("creating an inverse keeps the source one-page limit and creates a many-page inverse", () => {
  const operations = buildCreateInverseRelationOperations({
    workspaceId: "workspace-1",
    sourceTableId: "sales",
    sourceFieldId: "sales-product",
    sourceConfig: { targetTableId: "products", cardinality: "one" },
    targetTableId: "products",
    inverseFieldId: "products-sales",
    inverseName: "Sales",
    inverseRank: "a1",
  });

  assert.deepEqual(operations.map((operation) => operation.command), [
    "createTableField",
    "updateTableField",
  ]);

  assert.deepEqual(operations[0].args, {
    tableId: "products",
    name: "Sales",
    type: "relation",
    rank: "a1",
    config: { targetTableId: "sales", cardinality: "many" },
  });

  assert.deepEqual(operations[1].args, {
    tableId: "sales",
    config: {
      targetTableId: "products",
      cardinality: "one",
      twoWayFieldId: "products-sales",
    },
  });
});
