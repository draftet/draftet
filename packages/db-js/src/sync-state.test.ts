import test from "node:test";
import assert from "node:assert/strict";
import type { Operation } from "protocol-js";
import {
  applyOperationsToBlocks,
  cleanupUnretainedBlocks,
  createPendingOutboxTransaction,
  markOutboxAccepted,
  mergeChangedBlocks,
  rebasePendingTransactions,
  pendingOutboxTransactions,
  retainedBlockIdsForPages,
  shouldFlushOutboxTransaction,
  visiblePageBlocks,
  type OutboxTransaction,
  type StoredBlock,
} from "./index.js";

const workspaceId = "workspace-1";

test("page sync upserts changed blocks without deleting untouched local blocks", () => {
  const local = [
    block({ id: "page", type: "page", children: ["a", "b"] }),
    block({ id: "a", parentId: "page", text: "old a", updatedAt: "2026-08-17T10:00:00.000Z" }),
    block({ id: "b", parentId: "page", text: "old b", updatedAt: "2026-08-17T10:00:00.000Z" }),
  ];

  const merged = mergeChangedBlocks(local, [
    block({ id: "a", parentId: "page", text: "new a", updatedAt: "2026-08-17T11:00:00.000Z" }),
  ]);
  const byId = new Map(merged.map((item) => [item.id, item]));

  assert.equal(byId.get("a")?.text, "new a");
  assert.equal(byId.get("b")?.text, "old b");
});

test("soft-deleted blocks stop rendering but remain stored", () => {
  const blocks = [
    block({ id: "page", type: "page", children: ["a"] }),
    block({ id: "a", parentId: "page", alive: false }),
  ];

  assert.deepEqual(visiblePageBlocks(blocks, "page").map((item) => item.id), []);
  assert.equal(blocks.some((item) => item.id === "a"), true);
});

test("moved block is removed from old parent and appears under new parent", () => {
  const blocks = [
    block({ id: "page", type: "page", children: ["old", "new"] }),
    block({ id: "old", parentId: "page", children: ["child"] }),
    block({ id: "new", parentId: "page" }),
    block({ id: "child", parentId: "old" }),
  ];

  const operations: Operation[] = [
    { command: "listRemove", pointer: { table: "block", id: "old", workspaceId }, path: ["children"], args: { id: "child" } },
    { command: "setParent", pointer: { table: "block", id: "child", workspaceId }, path: [], args: { parentId: "new" } },
    { command: "insertChildrenAfter", pointer: { table: "block", id: "new", workspaceId }, path: ["children"], args: { ids: ["child"] } },
  ];

  const next = applyOperationsToBlocks(blocks, workspaceId, "2026-08-17T11:00:00.000Z", operations);
  const byId = new Map(next.map((item) => [item.id, item]));

  assert.deepEqual(byId.get("old")?.children, []);
  assert.deepEqual(byId.get("new")?.children, ["child"]);
  assert.equal(byId.get("child")?.parentId, "new");
});

test("pending local block is not overwritten by older server block", () => {
  const local = [
    block({ id: "page", type: "page" }),
    block({ id: "a", parentId: "page", text: "local pending", updatedAt: "2026-08-17T12:00:00.000Z" }),
  ];

  const merged = mergeChangedBlocks(local, [
    block({ id: "a", parentId: "page", text: "older server", updatedAt: "2026-08-17T11:00:00.000Z" }),
  ]);

  assert.equal(merged.find((item) => item.id === "a")?.text, "local pending");
});

test("newer server block overwrites local clean block", () => {
  const local = [
    block({ id: "page", type: "page" }),
    block({ id: "a", parentId: "page", text: "local", updatedAt: "2026-08-17T11:00:00.000Z" }),
  ];

  const merged = mergeChangedBlocks(local, [
    block({ id: "a", parentId: "page", text: "newer server", updatedAt: "2026-08-17T12:00:00.000Z" }),
  ]);

  assert.equal(merged.find((item) => item.id === "a")?.text, "newer server");
});

test("outbox flush keeps later pending rows when an earlier row fails", () => {
  const first = pending("first", "2026-08-17T10:00:00.000Z");
  const second = pending("second", "2026-08-17T10:01:00.000Z");
  const afterFailure = [{ ...first, status: "failed" as const, attemptCount: 1, lastError: "network" }, second];

  assert.deepEqual(pendingOutboxTransactions(afterFailure).map((item) => item.clientTransactionId), [
    "first",
    "second",
  ]);
});

test("accepted outbox rows are excluded from pendingOutbox", () => {
  const accepted = markOutboxAccepted(pending("accepted", "2026-08-17T10:00:00.000Z"));
  const stillPending = pending("pending", "2026-08-17T10:01:00.000Z");

  assert.deepEqual(pendingOutboxTransactions([accepted, stillPending]).map((item) => item.clientTransactionId), [
    "pending",
  ]);
});

test("a flush sends the user's transactions in this workspace in order, failed ones included", () => {
  const failed = { ...pending("old-failed", "2026-08-17T10:00:00.000Z"), status: "failed" as const };
  const offline = pending("offline-edit", "2026-08-17T10:01:00.000Z");
  const next = pending("new-edit", "2026-08-17T10:02:00.000Z");
  const otherUser = { ...pending("other-user", "2026-08-17T10:03:00.000Z"), actorId: "actor-2" };

  const selected = pendingOutboxTransactions([next, otherUser, offline, failed]).filter((transaction) =>
    shouldFlushOutboxTransaction(transaction, workspaceId, "actor-1"),
  );

  assert.deepEqual(selected.map((transaction) => transaction.clientTransactionId), ["old-failed", "offline-edit", "new-edit"]);
});

test("recent page cleanup does not delete blocks still needed by offline page", () => {
  const blocks = [
    block({ id: "offline-page", type: "page", children: ["shared"] }),
    block({ id: "recent-page", type: "page", children: ["shared"] }),
    block({ id: "shared", parentId: "offline-page" }),
  ];

  const cleaned = cleanupUnretainedBlocks(blocks, ["offline-page"]);

  assert.equal(cleaned.some((item) => item.id === "shared"), true);
  assert.equal(cleaned.some((item) => item.id === "recent-page"), false);
});

test("same block referenced by two local pages is retained until both pages are removed", () => {
  const blocks = [
    block({ id: "page-a", type: "page", children: ["shared"] }),
    block({ id: "page-b", type: "page", children: ["shared"] }),
    block({ id: "shared", parentId: "page-a" }),
  ];

  assert.equal(retainedBlockIdsForPages(blocks, ["page-a", "page-b"]).has("shared"), true);
  assert.equal(cleanupUnretainedBlocks(blocks, ["page-b"]).some((item) => item.id === "shared"), false);
});

test("local/server sync converges after push acceptance and pull", () => {
  const initial = [block({ id: "page", type: "page", children: [] })];
  const operations: Operation[] = [
    {
      command: "set",
      pointer: { table: "block", id: "local-child", workspaceId },
      path: [],
      args: {
        id: "local-child",
        type: "text",
        alive: true,
        children: [],
        properties: {},
      },
    },
    { command: "setParent", pointer: { table: "block", id: "local-child", workspaceId }, path: [], args: { parentId: "page" } },
    { command: "insertChildrenAfter", pointer: { table: "block", id: "page", workspaceId }, path: ["children"], args: { ids: ["local-child"] } },
  ];

  const localPending = applyOperationsToBlocks(initial, workspaceId, "2026-08-17T10:00:00.000Z", operations);
  const serverAccepted = applyOperationsToBlocks(initial, workspaceId, "2026-08-17T10:01:00.000Z", operations);
  const localAfterPull = mergeChangedBlocks(localPending, serverAccepted);

  assert.deepEqual(sortBlocks(localAfterPull), sortBlocks(serverAccepted));
});

test("two offline clients converge after both push and later pull latest server blocks", () => {
  const initial = [
    block({ id: "page", type: "page", children: ["shared"] }),
    block({ id: "shared", parentId: "page", text: "initial", updatedAt: "2026-08-17T09:00:00.000Z" }),
  ];

  const clientAOps: Operation[] = [
    {
      command: "update",
      pointer: { table: "block", id: "shared", workspaceId },
      path: [],
      args: { type: "heading_1" },
    },
  ];
  const clientBOps: Operation[] = [
    {
      command: "update",
      pointer: { table: "block", id: "shared", workspaceId },
      path: [],
      args: { type: "heading_2" },
    },
  ];

  let clientA = applyOperationsToBlocks(initial, workspaceId, "2026-08-17T10:00:00.000Z", clientAOps);
  let clientB = applyOperationsToBlocks(initial, workspaceId, "2026-08-17T10:01:00.000Z", clientBOps);

  let server = applyOperationsToBlocks(initial, workspaceId, "2026-08-17T10:02:00.000Z", clientAOps);
  clientA = mergeChangedBlocks(clientA, server);

  server = applyOperationsToBlocks(server, workspaceId, "2026-08-17T10:03:00.000Z", clientBOps);
  clientB = mergeChangedBlocks(clientB, server);

  assert.notDeepEqual(sortBlocks(clientA), sortBlocks(server));

  clientA = mergeChangedBlocks(clientA, server);

  assert.deepEqual(sortBlocks(clientA), sortBlocks(server));
  assert.deepEqual(sortBlocks(clientB), sortBlocks(server));
  assert.equal(clientA.find((item) => item.id === "shared")?.type, "heading_2");
});

function pending(clientTransactionId: string, clientCreatedAt: string): OutboxTransaction {
  return createPendingOutboxTransaction({
    id: `local-${clientTransactionId}`,
    workspaceId,
    actorId: "actor-1",
    deviceId: "device-1",
    clientTransactionId,
    clientCreatedAt,
    operations: [],
  });
}

function sortBlocks(blocks: StoredBlock[]): StoredBlock[] {
  return [...blocks].sort((a, b) => a.id.localeCompare(b.id));
}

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
    updatedAt: "2026-08-17T09:00:00.000Z",
    ...attrs,
  };
}

test("a sync answered before a pending transaction was sent doesn't undo it", () => {
  const created = block({ id: "new", parentId: "page", text: "kept", textSpans: [{ insert: "kept" }] });
  const server = [block({ id: "page", type: "page", children: ["old"] }), block({ id: "old", parentId: "page" }), created];
  const transaction = {
    ...pending("create", "2026-08-17T10:00:00.000Z"),
    operations: [
      { command: "set", pointer: { table: "block", id: "new", workspaceId }, path: [], args: { id: "new", type: "text", alive: true, children: [], properties: {} } },
      { command: "setParent", pointer: { table: "block", id: "new", workspaceId }, path: [], args: { parentId: "page" } },
      { command: "listAfter", pointer: { table: "block", id: "page", workspaceId }, path: ["children"], args: { id: "new", afterId: "old" } },
    ] satisfies Operation[],
  };

  const rebased = new Map(rebasePendingTransactions(server, [transaction]).map((item) => [item.id, item]));

  assert.deepEqual(rebased.get("page")?.children, ["old", "new"]);
  assert.equal(rebased.get("new")?.text, "kept");
  assert.deepEqual(rebasePendingTransactions(server, [{ ...transaction, status: "accepted" }]), server);
});

