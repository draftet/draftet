import test from "node:test";
import assert from "node:assert/strict";
import fc from "fast-check";
import type { Operation, UUID } from "protocol-js";
import {
  applyOperationsToBlocks,
  createPendingOutboxTransaction,
  markOutboxAccepted,
  markOutboxFailed,
  type OutboxTransaction,
  type StoredBlock,
} from "./index.js";

const workspaceId = "workspace-1";
const rootId = "page-root";

type ModelCommand =
  | { type: "create"; id: UUID; parentId: UUID }
  | { type: "delete"; id: UUID }
  | { type: "move"; id: UUID; parentId: UUID }
  | { type: "toggle"; id: UUID };

test("random tree operations preserve block tree invariants", () => {
  fc.assert(
    fc.property(commandSequence(), (commands) => {
      let blocks = [block({ id: rootId, type: "page" })];

      for (let index = 0; index < commands.length; index += 1) {
        const operations = commandToOperations(commands[index], blocks);
        blocks = applyOperationsToBlocks(blocks, workspaceId, changedAt(index), operations);

        assertNoDuplicateChildren(blocks);
        assertVisibleChildHasMatchingParent(blocks);
        assertVisibleChildHasSingleParent(blocks);
        assertRenderedTreeExcludesDeletedBlocks(blocks);
      }
    }),
    { numRuns: 200 },
  );
});

test("retrying list operations does not duplicate child ids", () => {
  fc.assert(
    fc.property(commandSequence(), (commands) => {
      let blocks = [block({ id: rootId, type: "page" })];

      for (let index = 0; index < commands.length; index += 1) {
        const operations = commandToOperations(commands[index], blocks);
        const at = changedAt(index);
        blocks = applyOperationsToBlocks(blocks, workspaceId, at, operations);
        blocks = applyOperationsToBlocks(blocks, workspaceId, at, operations);

        assertNoDuplicateChildren(blocks);
        assertVisibleChildHasSingleParent(blocks);
      }
    }),
    { numRuns: 200 },
  );
});

test("random outbox state transitions keep accepted terminal and metadata stable", () => {
  fc.assert(
    fc.property(fc.array(fc.constantFrom<"fail" | "accept">("fail", "accept"), { minLength: 1, maxLength: 50 }), (events) => {
      const initial = createPendingOutboxTransaction({
        id: "local-tx-1",
        workspaceId,
        actorId: "actor-1",
        deviceId: "device-1",
        clientTransactionId: "client-tx-1",
        clientCreatedAt: "2026-08-17T17:00:00.000Z",
        operations: [],
      });

      let tx: OutboxTransaction = initial;
      let accepted = false;
      let failuresBeforeAccept = 0;

      for (const event of events) {
        if (event === "accept") {
          accepted = true;
          tx = markOutboxAccepted(tx);
        } else {
          if (!accepted) failuresBeforeAccept += 1;
          tx = markOutboxFailed(tx, "network");
        }

        assert.equal(tx.clientTransactionId, initial.clientTransactionId);
        assert.equal(tx.clientCreatedAt, initial.clientCreatedAt);
        assert.equal(tx.deviceId, initial.deviceId);

        if (accepted) {
          assert.equal(tx.status, "accepted");
          assert.equal(tx.attemptCount, failuresBeforeAccept);
        }
      }
    }),
    { numRuns: 200 },
  );
});

function commandSequence() {
  return fc
    .array(
      fc.record({
        type: fc.constantFrom<ModelCommand["type"]>("create", "delete", "move", "toggle"),
        a: fc.integer({ min: 1, max: 8 }),
        b: fc.integer({ min: 0, max: 8 }),
      }),
      { minLength: 1, maxLength: 80 },
    )
    .map((commands) =>
      commands.map((command): ModelCommand => {
        const id = blockId(command.a);
        const parentId = command.b === 0 ? rootId : blockId(command.b);

        switch (command.type) {
          case "create":
            return { type: "create", id, parentId };
          case "delete":
            return { type: "delete", id };
          case "move":
            return { type: "move", id, parentId };
          case "toggle":
            return { type: "toggle", id };
        }
      }),
    );
}

function commandToOperations(command: ModelCommand, blocks: StoredBlock[]): Operation[] {
  const byId = new Map(blocks.map((item) => [item.id, item]));

  switch (command.type) {
    case "create": {
      if (command.id === rootId || byId.has(command.id) || !byId.has(command.parentId)) return [];

      return [
        {
          command: "set",
          pointer: { table: "block", id: command.id, workspaceId },
          path: [],
          args: {
            id: command.id,
            type: "text",
            alive: true,
            children: [],
            properties: {},
          },
        },
        {
          command: "setParent",
          pointer: { table: "block", id: command.id, workspaceId },
          path: [],
          args: { parentId: command.parentId },
        },
        {
          command: "insertChildrenAfter",
          pointer: { table: "block", id: command.parentId, workspaceId },
          path: ["children"],
          args: { ids: [command.id] },
        },
      ];
    }

    case "delete": {
      const block = byId.get(command.id);
      if (!block || command.id === rootId || !block.parentId) return [];

      return [
        {
          command: "update",
          pointer: { table: "block", id: command.id, workspaceId },
          path: [],
          args: { alive: false },
        },
        {
          command: "listRemove",
          pointer: { table: "block", id: block.parentId, workspaceId },
          path: ["children"],
          args: { id: command.id },
        },
      ];
    }

    case "move": {
      const block = byId.get(command.id);
      const nextParent = byId.get(command.parentId);
      if (!block || !nextParent || command.id === rootId || command.id === command.parentId) return [];
      if (isDescendant(command.parentId, command.id, blocks)) return [];

      return [
        ...(block.parentId
          ? [
              {
                command: "listRemove" as const,
                pointer: { table: "block" as const, id: block.parentId, workspaceId },
                path: ["children"] as ["children"],
                args: { id: command.id },
              },
            ]
          : []),
        {
          command: "setParent",
          pointer: { table: "block", id: command.id, workspaceId },
          path: [],
          args: { parentId: command.parentId },
        },
        {
          command: "insertChildrenAfter",
          pointer: { table: "block", id: command.parentId, workspaceId },
          path: ["children"],
          args: { ids: [command.id] },
        },
      ];
    }

    case "toggle": {
      const block = byId.get(command.id);
      if (!block) return [];

      return [
        {
          command: "update",
          pointer: { table: "block", id: command.id, workspaceId },
          path: [],
          args: { properties: { ...block.properties, checked: block.properties.checked !== true } },
        },
      ];
    }
  }
}

function assertNoDuplicateChildren(blocks: StoredBlock[]): void {
  for (const block of blocks) {
    assert.equal(new Set(block.children).size, block.children.length, `duplicate child in ${block.id}`);
  }
}

function assertVisibleChildHasMatchingParent(blocks: StoredBlock[]): void {
  const byId = new Map(blocks.map((block) => [block.id, block]));

  for (const parent of blocks) {
    for (const childId of parent.children) {
      const child = byId.get(childId);
      if (!child || !child.alive) continue;

      assert.equal(child.parentId, parent.id, `${child.id} should point to ${parent.id}`);
    }
  }
}

function assertVisibleChildHasSingleParent(blocks: StoredBlock[]): void {
  const seen = new Map<UUID, UUID>();
  const alive = new Set(blocks.filter((block) => block.alive).map((block) => block.id));

  for (const parent of blocks) {
    for (const childId of parent.children) {
      if (!alive.has(childId)) continue;
      const existingParent = seen.get(childId);
      assert.equal(existingParent, undefined, `${childId} appears under ${existingParent} and ${parent.id}`);
      seen.set(childId, parent.id);
    }
  }
}

function assertRenderedTreeExcludesDeletedBlocks(blocks: StoredBlock[]): void {
  const byId = new Map(blocks.map((block) => [block.id, block]));
  const rendered = renderedDescendants(rootId, blocks);

  for (const id of rendered) {
    assert.equal(byId.get(id)?.alive, true, `${id} should not render when deleted`);
  }
}

function renderedDescendants(id: UUID, blocks: StoredBlock[]): UUID[] {
  const byId = new Map(blocks.map((block) => [block.id, block]));
  const result: UUID[] = [];
  const queue = [...(byId.get(id)?.children ?? [])];

  while (queue.length > 0) {
    const nextId = queue.shift()!;
    const block = byId.get(nextId);
    if (!block || !block.alive) continue;

    result.push(block.id);
    queue.push(...block.children);
  }

  return result;
}

function isDescendant(candidateId: UUID, ancestorId: UUID, blocks: StoredBlock[]): boolean {
  return renderedDescendants(ancestorId, blocks).includes(candidateId);
}

function blockId(index: number): UUID {
  return `block-${index}`;
}

function changedAt(index: number): string {
  return `2026-08-17T17:00:${String(index % 60).padStart(2, "0")}.000Z`;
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
    updatedAt: "2026-08-17T16:00:00.000Z",
    ...attrs,
  };
}
