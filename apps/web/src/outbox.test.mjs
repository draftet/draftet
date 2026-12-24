import test from "node:test";
import assert from "node:assert/strict";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import { createLocalStore } from "./localStore.ts";

async function database() {
  const sqlite3 = await sqlite3InitModule();
  const raw = new sqlite3.oo1.DB(":memory:", "c");
  const bind = (params) => (params && params.length > 0 ? params : undefined);
  return {
    run: (sql, params) => raw.exec({ sql, bind: bind(params) }),
    exec(sql, params) {
      const resultRows = [];
      const columnNames = [];
      raw.exec({ sql, bind: bind(params), rowMode: "array", resultRows, columnNames });
      return columnNames.length > 0 ? [{ columns: columnNames, values: resultRows }] : [];
    },
  };
}

let clock = 0;
const transaction = (id, actorId = "a") => ({
  id,
  workspaceId: "w",
  actorId,
  deviceId: "d",
  clientTransactionId: id,
  clientCreatedAt: new Date(Date.UTC(2026, 0, 1) + (clock += 1000)).toISOString(),
  operations: [{ command: "set", pointer: { table: "block", id: `${id}-block` }, path: [], args: { id: `${id}-block`, type: "todo" } }],
});

const statuses = (db) => Object.fromEntries((db.exec("SELECT id, status FROM outbox_transactions ORDER BY id")[0]?.values ?? []).map(([id, status]) => [id, status]));

test("an accepted transaction leaves the outbox, with the bases it was the last to change", async () => {
  const db = await database();
  const store = createLocalStore(db);
  const a = store.forUser("a");
  await a.applyLocalTransaction(transaction("t1"));
  await a.applyLocalTransaction(transaction("t2"));
  await store.forUser("b").enqueueOutbox({ ...transaction("t1", "b"), id: "b-t1" });
  assert.deepEqual([...(await a.offlineBases("w")).keys()].sort(), ["t1-block", "t2-block"]);

  await a.markOutboxAccepted("t1");
  assert.deepEqual(statuses(db), { "b-t1": "pending", t2: "pending" });
  assert.deepEqual([...(await a.offlineBases("w")).keys()], ["t2-block"]);
  assert.deepEqual((await a.pendingOutbox()).map(({ id }) => id), ["t2"]);
});

test("merged offline edits leave the outbox; those not merged stay held", async () => {
  const db = await database();
  const a = createLocalStore(db).forUser("a");
  await a.applyLocalTransaction(transaction("t1"), [], true);
  await a.applyLocalTransaction(transaction("t2"), [], true);
  const [first] = await a.heldTransactions("w");

  await a.finishOfflineMerges("w", [first.clientTransactionId]);
  assert.deepEqual((await a.heldTransactions("w")).map(({ id }) => id), Object.keys(statuses(db)));
  assert.equal(Object.keys(statuses(db)).length, 1);
});

test("opening the store removes only the accepted transactions of before", async () => {
  const db = await database();
  const a = createLocalStore(db).forUser("a");
  for (const status of ["pending", "failed", "held", "rejected", "kept", "accepted"]) {
    await a.enqueueOutbox(transaction(status));
    db.run("UPDATE outbox_transactions SET status = ? WHERE id = ?", [status, status]);
  }
  createLocalStore(db);
  assert.deepEqual(Object.keys(statuses(db)), ["failed", "held", "kept", "pending", "rejected"]);
});

test("a single pending transaction and the unsent count match the lists", async () => {
  const db = await database();
  const store = createLocalStore(db);
  const a = store.forUser("a");
  assert.equal(await a.unsentOutboxCount(), 0);
  for (const status of ["pending", "failed", "held", "rejected", "kept"]) {
    await a.enqueueOutbox(transaction(status));
    db.run("UPDATE outbox_transactions SET status = ? WHERE id = ?", [status, status]);
  }
  await store.forUser("b").enqueueOutbox(transaction("other", "b"));

  assert.equal(await a.unsentOutboxCount(), (await a.unsentOutbox()).length);
  const pending = await a.pendingOutbox();
  assert.deepEqual(pending.map(({ id }) => id), ["pending", "failed"]);
  for (const id of ["pending", "failed", "held", "rejected", "kept", "other", "missing"]) {
    assert.deepEqual(await a.pendingTransaction(id), pending.find((found) => found.clientTransactionId === id) ?? null);
  }
});
