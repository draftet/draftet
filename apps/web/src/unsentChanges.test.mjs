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

const cell = (rowId, value) => ({
  command: "setTableCell",
  pointer: { table: "table_cell", id: `${rowId}:notes`, workspaceId: "w" },
  path: [],
  args: { tableId: "t", rowId, fieldId: "notes", value },
});

const submit = (store, id, operations, more = {}) =>
  store.applyLocalTransaction({
    id,
    workspaceId: "w",
    actorId: "a",
    deviceId: "d",
    clientTransactionId: id,
    clientCreatedAt: "2026-01-01T00:00:00Z",
    operations,
    ...more,
  });

const count = (db, table) => db.exec(`SELECT count(*) FROM ${table}`)[0].values[0][0];

const call = (requestId, status, createdAt = new Date().toISOString()) => ({
  requestId,
  workspaceId: "w",
  appId: "app",
  embedBlockId: null,
  kind: "mutation",
  name: "notes:add",
  args: { text: "Hi" },
  status,
  lastError: null,
  createdAt,
});

test("a new local schema keeps what wasn't sent and drops the rest", async () => {
  const db = await database();
  const store = createLocalStore(db).forUser("a");
  await submit(store, "t1", [cell("r1", "typed")]);
  db.run("INSERT INTO meta (user_id, key, value) VALUES ('a', 'k', 'v')");
  // As the version before this one had it.
  db.run("ALTER TABLE outbox_transactions DROP COLUMN labels_json");
  db.run("DROP TABLE unsent_calls");
  db.run("DROP TABLE cell_drafts");
  db.run("PRAGMA user_version = 3");

  const upgraded = createLocalStore(db).forUser("a");
  const [pending] = await upgraded.pendingOutbox();
  assert.equal(pending.operations[0].args.value, "typed");
  assert.equal(count(db, "meta"), 0);
  await upgraded.saveCall(call("c1", "queued"));
  assert.equal(await upgraded.unsentCount(), 2);
});

test("an account that goes keeps what wasn't sent only when asked to", async () => {
  const db = await database();
  const store = createLocalStore(db).forUser("a");
  await submit(store, "t1", [cell("r1", "one")]);
  await submit(store, "t2", [cell("r1", "two")]);
  await store.markOutboxAccepted("t1");
  await store.removeAccount("a", { keepUnsent: true });
  assert.deepEqual((await store.pendingOutbox()).map((transaction) => transaction.clientTransactionId), ["t2"]);

  await store.markOutboxAccepted("t2");
  await store.removeAccount("a", { keepUnsent: true });
  assert.equal(count(db, "outbox_transactions"), 0);

  await submit(store, "t3", [cell("r1", "three")]);
  await store.removeAccount("a");
  assert.equal(count(db, "outbox_transactions"), 0);
});

test("a page edited offline stays with the blocks above it", async () => {
  const db = await database();
  const store = createLocalStore(db).forUser("a");
  const block = (id, parentId, type) =>
    db.run(
      `INSERT INTO blocks (user_id, id, workspace_id, space_id, type, parent_id, properties_json, children_json, text_spans_json, text, alive)
       VALUES ('a', ?, 'w', 's', ?, ?, '{}', '[]', '[]', '', 1)`,
      [id, type, parentId],
    );
  block("page", null, "page");
  block("text", "page", "text");
  block("other", null, "page");
  db.run("INSERT INTO local_bases (user_id, block_id, workspace_id, content_json, last_transaction_id) VALUES ('a', 'text', 'w', NULL, 't')");
  await submit(store, "t", [cell("r1", "x")]);

  await store.removeAccount("a", { keepUnsent: true });
  assert.deepEqual(db.exec("SELECT id FROM blocks ORDER BY id")[0].values.flat(), ["page", "text"]);
});

test("a refused paste is sent again one cell at a time, in order", async () => {
  const store = createLocalStore(await database()).forUser("a");
  await submit(store, "paste", [cell("r1", "a"), cell("r2", "b")], { labels: { table: "Tasks" } });
  await submit(store, "put off", [cell("r1", "p")]);
  await submit(store, "later", [cell("r1", "c")]);
  await store.markOutboxRefused("put off", "kept", "Forbidden");

  assert.equal(await store.splitTransaction("paste"), true);
  const pending = await store.pendingOutbox();
  assert.deepEqual(pending.map((transaction) => transaction.operations.map((operation) => operation.args.value)), [["a"], ["b"], ["c"]]);
  assert.equal(new Set(pending.map((transaction) => transaction.clientTransactionId)).size, 3);
  assert.equal(pending[2].clientTransactionId, "later");
  assert.equal(pending[0].labels.table, "Tasks");
  assert.equal(await store.splitTransaction("later"), false);
  // Those put off keep their place too.
  await store.releaseKept("w");
  assert.deepEqual((await store.pendingOutbox()).map((transaction) => transaction.operations[0].args.value), ["a", "b", "p", "c"]);
});

test("refused changes are listed until sent again or discarded", async () => {
  const store = createLocalStore(await database()).forUser("a");
  await submit(store, "refused", [cell("r1", "a")]);
  await submit(store, "waiting", [cell("r2", "b")]);
  await store.markOutboxRefused("refused", "rejected", "The row was deleted");

  const listed = await store.unsentChanges("w");
  assert.equal(listed.waiting, 1);
  assert.deepEqual(listed.transactions.map((transaction) => [transaction.clientTransactionId, transaction.lastError]), [["refused", "The row was deleted"]]);

  await store.retryTransaction("refused");
  assert.deepEqual((await store.pendingOutbox()).map((transaction) => transaction.clientTransactionId), ["refused", "waiting"]);

  // Only what was refused can be discarded.
  await store.discardTransaction("waiting");
  await store.markOutboxRefused("refused", "rejected", "The row was deleted");
  await store.discardTransaction("refused");
  assert.equal(await store.unsentCount(), 1);
});

test("a cell waits for its row to be created", async () => {
  const store = createLocalStore(await database()).forUser("a");
  await submit(store, "row", [
    { command: "createTableRow", pointer: { table: "block", id: "r1", workspaceId: "w" }, path: [], args: { tableId: "t" } },
  ]);
  assert.equal(await store.needKeptRow([cell("r1", "a")]), false);
  await store.markOutboxRefused("row", "kept", "Forbidden");
  assert.equal(await store.needKeptRow([cell("r1", "a")]), true);
  assert.equal(await store.needKeptRow([cell("r2", "a")]), false);
});

test("calls are listed once they failed or got no answer", async () => {
  const store = createLocalStore(await database()).forUser("a");
  await store.saveCall(call("queued", "queued"));
  await store.saveCall(call("sending", "sending"));
  await store.saveCall(call("lost", "sending", "2026-01-01T00:00:00Z"));
  await store.saveCall(call("failed", "sending"));
  await store.updateCall("failed", "failed", "No");

  const listed = await store.unsentChanges("w");
  assert.deepEqual(listed.calls.map((item) => item.requestId), ["lost", "failed"]);
  assert.equal(listed.waiting, 1);
  assert.deepEqual((await store.queuedCalls("w")).map((item) => item.args), [{ text: "Hi" }]);
  await store.dropCall("failed");
  assert.equal(await store.unsentCount(), 3);
});

test("drafts are kept per tab", async () => {
  const store = createLocalStore(await database()).forUser("a");
  const draft = { workspaceId: "w", tableId: "t", rowId: "r1", fieldId: "notes", base: null, labels: null, updatedAt: "2026-01-01T00:00:00Z" };
  await store.saveDraft({ ...draft, value: "one", tabId: "x" });
  await store.saveDraft({ ...draft, value: "one more", tabId: "x" });
  await store.saveDraft({ ...draft, value: "two", tabId: "y" });
  assert.deepEqual((await store.unsentChanges("w")).drafts.map((item) => item.value).sort(), ["one more", "two"]);
  await store.dropDraft("r1", "notes", "x");
  assert.deepEqual((await store.unsentChanges("w")).drafts.map((item) => item.tabId), ["y"]);
});

test("going offline splits what writes pages without changing the order", async () => {
  const db = await database();
  const store = createLocalStore(db).forUser("a");
  const text = { command: "set", pointer: { table: "block", id: "b", workspaceId: "w" }, path: ["properties"], args: { a: 1 } };
  await submit(store, "t1", [cell("r1", "a")]);
  await store.enqueueOutbox({
    id: "t2",
    workspaceId: "w",
    actorId: "a",
    deviceId: "d",
    clientTransactionId: "t2",
    clientCreatedAt: "2026-01-01T00:00:00Z",
    operations: [text, cell("r1", "b")],
    labels: null,
  });
  await submit(store, "t3", [cell("r1", "put off")]);
  await submit(store, "t4", [cell("r1", "c")]);
  await store.markOutboxRefused("t3", "kept", "Forbidden");
  await store.holdUnsent("w");
  await store.releaseKept("w");
  assert.deepEqual((await store.pendingOutbox()).map((transaction) => transaction.operations.map((operation) => operation.args.value)), [["a"], ["b"], ["put off"], ["c"]]);
  assert.equal((await store.heldTransactions("w")).length, 1);
});

test("typed text that's in the outbox isn't a draft any more", async () => {
  const db = await database();
  const store = createLocalStore(db).forUser("a");
  const draft = (tabId, value) => ({ workspaceId: "w", tableId: "t", rowId: "r1", fieldId: "notes", value, base: null, labels: {}, tabId, updatedAt: "2026-01-01T00:00:00Z" });
  await store.saveDraft(draft("one", "saved "));
  await store.saveDraft(draft("two", "other"));
  await submit(store, "t1", [cell("r1", "saved")]);
  assert.deepEqual((await store.unsentChanges("w")).drafts.map((left) => left.value), ["other"]);
});
