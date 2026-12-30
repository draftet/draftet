import test from "node:test";
import assert from "node:assert/strict";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import { createLocalStore } from "./localStore.ts";
import { registerTableQueryFunctions } from "./tableQuery.mjs";

const tableId = "table";
const fields = [
  { id: "title", n: 1, type: "title", config: {} },
  { id: "notes", n: 2, type: "text", config: {} },
  { id: "links", n: 3, type: "relation", config: { cardinality: "many" } },
];

async function keptTable() {
  const sqlite3 = await sqlite3InitModule();
  const raw = new sqlite3.oo1.DB(":memory:", "c");
  const bind = (params) => (params && params.length > 0 ? params : undefined);
  const db = {
    run: (sql, params) => raw.exec({ sql, bind: bind(params) }),
    exec(sql, params) {
      const resultRows = [];
      const columnNames = [];
      raw.exec({ sql, bind: bind(params), rowMode: "array", resultRows, columnNames });
      return columnNames.length > 0 ? [{ columns: columnNames, values: resultRows }] : [];
    },
  };
  const store = createLocalStore(db).forUser("a");
  db.run("INSERT INTO kept_tables (user_id, table_id, workspace_id, cursor, complete, fields_json) VALUES ('a', ?, 'w', 'c0', 1, ?)", [
    tableId,
    JSON.stringify(fields),
  ]);
  db.run(
    `INSERT INTO kept_table_rows (user_id, table_id, row_id, rank, title, updated_at, cells_json)
     VALUES ('a', ?, 'r1', 1, 'One', '2026-01-01T00:00:00Z', '{"2":"server"}')`,
    [tableId],
  );

  const row = (rowId) => {
    const [found] = db.exec("SELECT title, cells_json FROM kept_table_rows WHERE user_id = 'a' AND table_id = ? AND row_id = ?", [tableId, rowId]);
    if (!found?.values.length) return null;
    const [title, cells] = found.values[0];
    return { title, cells: JSON.parse(cells) };
  };

  // A step of the table's sync that answers with `changes`, or can't reach the server.
  const step = async (changes) => {
    globalThis.fetch = async () => {
      if (!changes) throw new TypeError("offline");
      return new Response(
        JSON.stringify({ tableId, cursor: "c1", rows: [], cells: [], removed: [], positions: [], people: [], pending: {}, reload: false, ...changes }),
      );
    };
    return store.syncTableStep("w", tableId, "https://server/api/tables/table", null);
  };

  const submit = (clientTransactionId, operations) =>
    store.applyLocalTransaction({
      id: clientTransactionId,
      workspaceId: "w",
      actorId: "a",
      deviceId: "d",
      clientTransactionId,
      clientCreatedAt: new Date().toISOString(),
      operations,
    });

  return { db, row, step, submit, store };
}

const cell = (rowId, fieldId, value) => ({
  command: "setTableCell",
  pointer: { table: "table_cell", id: `${rowId}:${fieldId}` },
  path: [],
  args: { tableId, rowId, fieldId, value },
});

test("unsent table changes show on the table's copy and stay on top of what the server sends", async () => {
  const { db, row, step, submit } = await keptTable();

  await submit("t1", [
    cell("r1", "notes", "mine"),
    cell("r1", "title", "Renamed"),
    { command: "addTableRelation", pointer: { table: "table_cell", id: "r1:links" }, path: [], args: { tableId, rowId: "r1", fieldId: "links", targetRowId: "x" } },
    { command: "createTableRow", pointer: { table: "block", id: "r2" }, path: [], args: { tableId } },
  ]);
  assert.deepEqual(row("r1"), { title: "Renamed", cells: { 2: "mine", 3: ["x"] } });
  assert.ok(row("r2"));

  // Offline: nothing changes.
  await step(null);
  assert.deepEqual(row("r1"), { title: "Renamed", cells: { 2: "mine", 3: ["x"] } });

  // The server changes another value of the row: both show.
  await step({ cells: [{ n: 3, rows: [["r1", ["y"]]] }] });
  assert.deepEqual(row("r1"), { title: "Renamed", cells: { 2: "mine", 3: ["y", "x"] } });

  await submit("t2", [
    { command: "removeTableRelation", pointer: { table: "table_cell", id: "r1:links" }, path: [], args: { tableId, rowId: "r1", fieldId: "links", targetRowId: "y" } },
    cell("r1", "notes", null),
  ]);
  assert.deepEqual(row("r1"), { title: "Renamed", cells: { 3: ["x"] } });

  // Refused: once the copy syncs, the server's rows show again.
  db.run("UPDATE outbox_transactions SET status = 'rejected'");
  await step({});
  assert.deepEqual(row("r1"), { title: "One", cells: { 2: "server", 3: ["y"] } });
  assert.equal(row("r2"), null);
});

test("views hear that a change the server didn't take is gone, also when it sends nothing new", async () => {
  const { db, row, step, submit } = await keptTable();
  await submit("t1", [cell("r1", "notes", "mine")]);
  // Someone else's value comes while this one waits: it stays below.
  await step({ cells: [{ n: 2, rows: [["r1", "theirs"]] }] });
  assert.equal(row("r1").cells[2], "mine");
  assert.equal((await step({})).changed, false);

  // The server kept theirs.
  db.run("UPDATE outbox_transactions SET status = 'accepted'");
  assert.equal((await step({})).changed, true);
  assert.equal(row("r1").cells[2], "theirs");
  assert.equal((await step({})).changed, false);
});

test("a change put off shows until it's discarded", async () => {
  const { row, submit, store } = await keptTable();
  await submit("t1", [cell("r1", "notes", "mine")]);
  await submit("t2", [cell("r1", "title", "Renamed")]);
  await store.markOutboxRefused("t1", "kept", "Forbidden");
  assert.deepEqual(await store.discardTransaction("t1"), [tableId]);
  assert.deepEqual(row("r1"), { title: "Renamed", cells: { 2: "server" } });
});

test("a row deleted here comes back when the server refuses it", async () => {
  const { db, row, step, submit } = await keptTable();

  await submit("t1", [{ command: "deleteTableRow", pointer: { table: "block", id: "r1" }, path: [], args: { tableId } }]);
  assert.equal(row("r1"), null);

  db.run("UPDATE outbox_transactions SET status = 'rejected'");
  await step({});
  assert.deepEqual(row("r1"), { title: "One", cells: { 2: "server" } });
});

test("reorderTableRow, duplicateTableRow, and moveTableRow apply optimistically and revert when rejected", async () => {
  const { db, row, step, submit } = await keptTable();
  const targetTableId = "table2";
  db.run("INSERT INTO kept_tables (user_id, table_id, workspace_id, cursor, complete, fields_json) VALUES ('a', ?, 'w', 'c0', 1, ?)", [
    targetTableId,
    JSON.stringify(fields),
  ]);
  db.run(
    `INSERT INTO kept_table_rows (user_id, table_id, row_id, rank, title, updated_at, cells_json)
     VALUES ('a', ?, 'r2', 2, 'Two', '2026-01-01T00:00:00Z', '{"2":"second"}'),
            ('a', ?, 'r3', 3, 'Three', '2026-01-01T00:00:00Z', '{}')`,
    [tableId, tableId],
  );

  // Reorder r3 before r1 in view v1
  await submit("t-reorder", [
    { command: "reorderTableRow", pointer: { table: "block", id: "r3" }, path: [], args: { tableId, viewId: "v1", beforeRowId: "r1" } },
  ]);
  const [vOrder] = db.exec(
    `SELECT r.row_id FROM kept_table_rows r
     LEFT JOIN kept_view_positions p ON p.user_id = r.user_id AND p.view_id = 'v1' AND p.row_id = r.row_id
     WHERE r.user_id = 'a' AND r.table_id = ?
     ORDER BY COALESCE(p.rank, r.rank) ASC, r.row_id ASC`,
    [tableId],
  );
  assert.deepEqual(vOrder.values.map((r) => r[0]), ["r3", "r1", "r2"]);

  // Duplicate r1 into r1-copy
  await submit("t-dup", [
    { command: "duplicateTableRow", pointer: { table: "block", id: "r1-copy" }, path: [], args: { tableId, sourceRowId: "r1", beforeRowId: "r2" } },
  ]);
  assert.deepEqual(row("r1-copy"), { title: "One", cells: { 2: "server" } });

  // Move r2 from table to table2
  await submit("t-move", [
    { command: "moveTableRow", pointer: { table: "block", id: "r2" }, path: [], args: { sourceTableId: tableId, targetTableId, beforeRowId: null } },
  ]);
  assert.equal(row("r2"), null);
  const [movedInTarget] = db.exec("SELECT title, cells_json FROM kept_table_rows WHERE user_id = 'a' AND table_id = ? AND row_id = 'r2'", [targetTableId]);
  assert.equal(movedInTarget.values[0][0], "Two");
  assert.equal(movedInTarget.values[0][1], "{}");

  // Reject all unsent ops and sync: original order, rows, and view positions return cleanly
  db.run("UPDATE outbox_transactions SET status = 'rejected'");
  await step({});
  const [revertedOrder] = db.exec(
    `SELECT r.row_id FROM kept_table_rows r
     LEFT JOIN kept_view_positions p ON p.user_id = r.user_id AND p.view_id = 'v1' AND p.row_id = r.row_id
     WHERE r.user_id = 'a' AND r.table_id = ?
     ORDER BY COALESCE(p.rank, r.rank) ASC, r.row_id ASC`,
    [tableId],
  );
  assert.deepEqual(revertedOrder.values.map((r) => r[0]), ["r1", "r2", "r3"]);
  assert.equal(row("r1-copy"), null);
  assert.deepEqual(row("r2"), { title: "Two", cells: { 2: "second" } });
});

test("a local edit sorts a view again only when it's of a field the view depends on", async () => {
  const sqlite3 = await sqlite3InitModule();
  const raw = new sqlite3.oo1.DB(":memory:", "c");
  registerTableQueryFunctions(sqlite3, raw);
  let sorts = 0;
  const bind = (params) => (params && params.length > 0 ? params : undefined);
  const store = createLocalStore({
    run: (sql, params) => raw.exec({ sql, bind: bind(params) }),
    exec(sql, params) {
      if (/\bORDER BY\b/.test(sql) && /kept_table_rows/.test(sql)) sorts += 1;
      const resultRows = [];
      const columnNames = [];
      raw.exec({ sql, bind: bind(params), rowMode: "array", resultRows, columnNames });
      return columnNames.length > 0 ? [{ columns: columnNames, values: resultRows }] : [];
    },
  }).forUser("a");
  const viewFields = [...fields, { id: "edited", n: 4, type: "last_edited_time", config: {} }];
  raw.exec({
    sql: "INSERT INTO kept_tables (user_id, table_id, workspace_id, cursor, complete, fields_json) VALUES ('a', ?, 'w', 'c0', 1, ?)",
    bind: [tableId, JSON.stringify(viewFields)],
  });
  raw.exec(
    `INSERT INTO kept_table_rows (user_id, table_id, row_id, rank, title, updated_at, cells_json)
     VALUES ('a', 'table', 'r1', 1, 'A', '2026-01-01T00:00:00Z', '{"2":"x"}'), ('a', 'table', 'r2', 2, 'B', '2026-01-02T00:00:00Z', '{"2":"x"}')`,
  );
  let count = 0;
  const submit = (operations) =>
    store.applyLocalTransaction({
      id: `t${(count += 1)}`,
      workspaceId: "w",
      actorId: "a",
      deviceId: "d",
      clientTransactionId: `t${count}`,
      clientCreatedAt: new Date().toISOString(),
      operations,
    });
  const view = async (query) => {
    const before = sorts;
    const { rows } = await store.queryTableView(tableId, { fields: viewFields, ...query }, 0, 10);
    return { ids: rows.map((row) => row.id), sorted: sorts > before };
  };
  const byTitle = { orderBy: [{ fieldId: "title", direction: "asc" }] };
  const byEdited = { orderBy: [{ fieldId: "edited", direction: "asc" }] };
  const withNotes = { filter: { fieldId: "notes", operator: "equals", value: "x" } };

  assert.deepEqual(await view(byTitle), { ids: ["r1", "r2"], sorted: true });
  assert.deepEqual((await view(byEdited)).ids, ["r1", "r2"]);
  assert.deepEqual((await view(withNotes)).ids, ["r1", "r2"]);

  await submit([cell("r1", "notes", "y")]);
  assert.deepEqual(await view(byTitle), { ids: ["r1", "r2"], sorted: false });
  assert.deepEqual((await view(withNotes)).ids, ["r2"]);
  assert.deepEqual((await view(byEdited)).ids, ["r2", "r1"]);

  await submit([cell("r1", "title", "C")]);
  assert.deepEqual((await view(byTitle)).ids, ["r2", "r1"]);

  // A cell together with a new row: the rows changed.
  await submit([{ command: "createTableRow", pointer: { table: "block", id: "r3" }, path: [], args: { tableId } }, cell("r3", "title", "D")]);
  assert.deepEqual((await view(byTitle)).ids, ["r2", "r1", "r3"]);
  await submit([cell("r2", "notes", "z"), { command: "deleteTableRow", pointer: { table: "block", id: "r2" }, path: [], args: { tableId } }]);
  assert.deepEqual((await view(byTitle)).ids, ["r1", "r3"]);
});
