import test from "node:test";
import assert from "node:assert/strict";
import type { Operation, TableCellValue } from "protocol-js";
import {
  applyOperationsToBlocks,
  createPendingOutboxTransaction,
  markOutboxAccepted,
  markOutboxFailed,
  sqliteSchema,
  type StoredBlock,
} from "./index.js";

const workspaceId = "workspace-1";
const changedAt = "2026-08-17T17:00:00.000Z";

test("applies create, parent, and child list operations locally", () => {
  const root = block({ id: "page-1", type: "page", children: [] });
  const childId = "block-1";

  const operations: Operation[] = [
    {
      command: "set",
      pointer: { table: "block", id: childId, workspaceId },
      path: [],
      args: {
        id: childId,
        type: "text",
        alive: true,
        children: [],
        properties: {},
      },
    },
    {
      command: "setParent",
      pointer: { table: "block", id: childId, workspaceId },
      path: [],
      args: { parentId: root.id },
    },
    {
      command: "insertChildrenAfter",
      pointer: { table: "block", id: root.id, workspaceId },
      path: ["children"],
      args: { ids: [childId] },
    },
  ];

  const blocks = applyOperationsToBlocks([root], workspaceId, changedAt, operations);
  const byId = new Map(blocks.map((item) => [item.id, item]));

  assert.deepEqual(byId.get(root.id)?.children, [childId]);
  assert.equal(byId.get(childId)?.parentId, root.id);
  assert.equal(byId.get(childId)?.updatedAt, changedAt);
});

test("applies soft delete and removes child from parent children locally", () => {
  const root = block({ id: "page-1", type: "page", children: ["block-1"] });
  const child = block({ id: "block-1", parentId: root.id });

  const operations: Operation[] = [
    {
      command: "update",
      pointer: { table: "block", id: child.id, workspaceId },
      path: [],
      args: { alive: false },
    },
    {
      command: "listRemove",
      pointer: { table: "block", id: root.id, workspaceId },
      path: ["children"],
      args: { id: child.id },
    },
  ];

  const blocks = applyOperationsToBlocks([root, child], workspaceId, changedAt, operations);
  const byId = new Map(blocks.map((item) => [item.id, item]));

  assert.equal(byId.get(child.id)?.alive, false);
  assert.deepEqual(byId.get(root.id)?.children, []);
  assert.equal(byId.get(child.id)?.parentId, null);
});

test("setParent keeps local parent pointers and children arrays consistent", () => {
  const oldParent = block({ id: "old-parent", type: "page", children: ["child"] });
  const newParent = block({ id: "new-parent", type: "page", children: [] });
  const child = block({ id: "child", type: "page", parentId: oldParent.id });

  const blocks = applyOperationsToBlocks([oldParent, newParent, child], workspaceId, changedAt, [
    {
      command: "setParent",
      pointer: { table: "block", id: child.id, workspaceId },
      path: [],
      args: { parentId: newParent.id },
    },
  ]);
  const byId = new Map(blocks.map((item) => [item.id, item]));

  assert.equal(byId.get(child.id)?.parentId, newParent.id);
  assert.deepEqual(byId.get(oldParent.id)?.children, []);
  assert.deepEqual(byId.get(newParent.id)?.children, [child.id]);
});

test("listAfter moves a local child out of its old parent", () => {
  const oldParent = block({ id: "old-parent", type: "page", children: ["child"] });
  const newParent = block({ id: "new-parent", type: "page", children: ["existing"] });
  const existing = block({ id: "existing", parentId: newParent.id });
  const child = block({ id: "child", type: "page", parentId: oldParent.id });

  const blocks = applyOperationsToBlocks([oldParent, newParent, existing, child], workspaceId, changedAt, [
    {
      command: "listAfter",
      pointer: { table: "block", id: newParent.id, workspaceId },
      path: ["children"],
      args: { id: child.id, afterId: existing.id },
    },
  ]);
  const byId = new Map(blocks.map((item) => [item.id, item]));

  assert.equal(byId.get(child.id)?.parentId, newParent.id);
  assert.deepEqual(byId.get(oldParent.id)?.children, []);
  assert.deepEqual(byId.get(newParent.id)?.children, [existing.id, child.id]);
});

test("insertChildrenAfter moves local children out of any old parent", () => {
  const oldParent = block({ id: "old-parent", type: "page", children: ["child-a", "child-b"] });
  const newParent = block({ id: "new-parent", type: "page", children: ["existing"] });
  const existing = block({ id: "existing", parentId: newParent.id });
  const childA = block({ id: "child-a", type: "page", parentId: oldParent.id });
  const childB = block({ id: "child-b", type: "page", parentId: oldParent.id });

  const blocks = applyOperationsToBlocks([oldParent, newParent, existing, childA, childB], workspaceId, changedAt, [
    {
      command: "insertChildrenAfter",
      pointer: { table: "block", id: newParent.id, workspaceId },
      path: ["children"],
      args: { ids: [childA.id, childB.id], afterId: existing.id },
    },
  ]);
  const byId = new Map(blocks.map((item) => [item.id, item]));

  assert.equal(byId.get(childA.id)?.parentId, newParent.id);
  assert.equal(byId.get(childB.id)?.parentId, newParent.id);
  assert.deepEqual(byId.get(oldParent.id)?.children, []);
  assert.deepEqual(byId.get(newParent.id)?.children, [existing.id, childA.id, childB.id]);
});

test("tracks outbox transitions without changing idempotency metadata", () => {
  const pending = createPendingOutboxTransaction({
    id: "local-tx-1",
    workspaceId,
    actorId: "actor-1",
    deviceId: "device-1",
    clientTransactionId: "client-tx-1",
    clientCreatedAt: changedAt,
    operations: [],
  });

  assert.equal(pending.status, "pending");
  assert.equal(pending.attemptCount, 0);

  const failed = markOutboxFailed(pending, "network down");
  assert.equal(failed.status, "failed");
  assert.equal(failed.attemptCount, 1);
  assert.equal(failed.clientTransactionId, pending.clientTransactionId);

  const accepted = markOutboxAccepted(failed);
  assert.equal(accepted.status, "accepted");
  assert.equal(accepted.lastError, null);
  assert.equal(accepted.clientCreatedAt, pending.clientCreatedAt);
});

test("applies table view field visibility locally", () => {
  const view = block({
    id: "view-1",
    type: "table_view",
    properties: {
      tableBlockId: "table-1",
      viewType: "grid",
      fieldOrder: [],
      fieldVisibility: {},
      filter: {},
      sort: [],
    },
  });

  const [updated] = applyOperationsToBlocks([view], workspaceId, changedAt, [{
    command: "setTableViewFieldVisibility",
    pointer: { table: "block", id: view.id, workspaceId },
    path: [],
    args: { tableId: "table-1", fieldId: "field-1", visible: false },
  }]);

  assert.deepEqual(updated.properties.fieldVisibility, { "field-1": false });
  assert.equal(updated.updatedAt, changedAt);
});

test("applies table view field ordering locally without changing visibility", () => {
  const view = block({
    id: "view-order-1",
    type: "table_view",
    properties: {
      tableBlockId: "table-1",
      viewType: "grid",
      fieldOrder: ["title", "hidden", "price"],
      fieldVisibility: { hidden: false },
      filter: {},
      sort: [],
    },
  });

  const [updated] = applyOperationsToBlocks([view], workspaceId, changedAt, [{
    command: "reorderTableViewField",
    pointer: { table: "block", id: view.id, workspaceId },
    path: [],
    args: { tableId: "table-1", fieldId: "price", beforeFieldId: "title" },
  }]);

  assert.deepEqual(updated.properties.fieldOrder, ["price", "title", "hidden"]);
  assert.deepEqual(updated.properties.fieldVisibility, { hidden: false });
});

test("local type conversion resets properties and preserves title", () => {
  const todo = block({
    id: "todo-1",
    type: "todo",
    properties: { checked: true },
    text: "Keep me",
  });

  const blocks = applyOperationsToBlocks([todo], workspaceId, changedAt, [
    {
      command: "update",
      pointer: { table: "block", id: todo.id, workspaceId },
      path: [],
      args: { type: "code" },
    },
  ]);

  assert.equal(blocks[0].type, "code");
  assert.deepEqual(blocks[0].properties, { language: "plaintext" });
  assert.equal(blocks[0].text, "Keep me");
});

function block(attrs: Partial<StoredBlock> & Pick<StoredBlock, "id">): StoredBlock {
  return {
    workspaceId,
    spaceId: "space-1",
    type: "text",
    alive: true,
    parentId: null,
    children: [],
    properties: {},
    text: "",
    textSpans: [],
    updatedAt: "2026-08-17T16:00:00.000Z",
    ...attrs,
  };
}
