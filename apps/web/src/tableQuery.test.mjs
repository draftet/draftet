import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import { sqliteSchema } from "db-js";
import { computedRollupValues, normalizeTime, queryTable, queryTableGroups, readRows, registerTableQueryFunctions, securedFilter, viewMetadata } from "./tableQuery.mjs";

// The server's answers (`Backend.TableQueryCasesTest` writes them) over a copy of its table.
const cases = JSON.parse(readFileSync(new URL("./tableQuery.cases.json", import.meta.url), "utf8"));

async function copyOfTable() {
  const sqlite3 = await sqlite3InitModule();
  const db = new sqlite3.oo1.DB(":memory:", "c");
  registerTableQueryFunctions(sqlite3, db);
  db.exec(sqliteSchema);
  // The user's copy; another account on the device keeps the same table with other rows.
  db.exec({
    sql: "INSERT INTO kept_tables (user_id, table_id, workspace_id, complete, fields_json) VALUES (?, ?, 'w', 1, ?)",
    bind: ["user", cases.tableId, JSON.stringify(cases.fields)],
  });
  db.exec({
    sql: "INSERT INTO kept_tables (user_id, table_id, workspace_id, complete, fields_json) VALUES ('other', ?, 'w', 1, '[]')",
    bind: [cases.tableId],
  });
  for (const [id, rank, title, createdAt, createdBy, updatedAt, updatedBy, uniqueNumber, cells] of cases.rows) {
    for (const user of ["user", "other"]) {
      db.exec({
        sql: `INSERT INTO kept_table_rows
                (user_id, table_id, row_id, rank, title, created_at, created_by, updated_at, updated_by, unique_number, cells_json)
              VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        bind: [user, cases.tableId, user === "user" ? id : `other-${id}`, rank, title, createdAt, createdBy, updatedAt, updatedBy, uniqueNumber, JSON.stringify(cells)],
      });
    }
  }
  for (const [viewId, rowId, rank] of cases.positions) {
    db.exec({
      sql: "INSERT INTO kept_view_positions (user_id, view_id, row_id, table_id, rank) VALUES ('user', ?, ?, ?, ?)",
      bind: [viewId, rowId, cases.tableId, rank],
    });
  }
  // The local store's interface for the user (`UserDb`).
  return {
    user: "user",
    exec(sql, params) {
      const columns = [];
      const values = db.exec({ sql, bind: params, rowMode: "array", returnValue: "resultRows", columnNames: columns });
      return [{ columns, values }];
    },
  };
}

test("views on the device's copy answer as the server", async () => {
  const db = await copyOfTable();
  const titles = new Map(cases.rows.map((row) => [row[0], row[2]]));
  const named = (ids) => ids.map((id) => `${titles.get(id) ?? "(untitled)"} ${id.slice(0, 4)}`);

  for (const query of cases.cases) {
    const { rows, total } = queryTable(
      db,
      cases.tableId,
      {
        filter: securedFilter(query.filter ?? null, query.securityFilter, query.actorId),
        orderBy: query.orderBy ?? [],
        viewId: query.viewId ?? null,
      },
      0,
      200,
    );
    const ids = rows.map((row) => row[0]);
    assert.deepEqual(named(ids), named(query.expected), JSON.stringify({ filter: query.filter, orderBy: query.orderBy, viewId: query.viewId }));
    assert.equal(total, query.expected.length);
  }
});

test("views on the device's copy have the server's fields and settings", () => {
  for (const { viewId, properties, expected } of cases.metadata) {
    const metadata = viewMetadata({
      tableId: cases.tableId,
      viewId,
      fields: cases.fields,
      properties,
      taskSource: cases.taskSource,
    });
    assert.deepEqual(metadata, expected, `view ${viewId}`);
  }
});

test("times compare as UTC, a date as its midnight", () => {
  assert.equal(normalizeTime("2026-01-01"), "2026-01-01T00:00:00.000000");
  assert.equal(normalizeTime("2026-01-01T10:30:00+02:00"), "2026-01-01T08:30:00.000000");
  assert.equal(normalizeTime("2026-01-01T10:30:00.25Z"), "2026-01-01T10:30:00.250000");
  assert.equal(normalizeTime(null), null);
});

test("rollups the server doesn't store are computed from the related table's copy", async () => {
  const sqlite3 = await sqlite3InitModule();
  const raw = new sqlite3.oo1.DB(":memory:", "c");
  registerTableQueryFunctions(sqlite3, raw);
  raw.exec(sqliteSchema);
  const db = {
    user: "user",
    exec(sql, params) {
      const columns = [];
      const values = raw.exec({ sql, bind: params, rowMode: "array", returnValue: "resultRows", columnNames: columns });
      return [{ columns, values }];
    },
  };
  const put = (tableId, fields, rows) => {
    raw.exec({ sql: "INSERT INTO kept_tables (user_id, table_id, workspace_id, complete, fields_json) VALUES ('user', ?, 'w', 1, ?)", bind: [tableId, JSON.stringify(fields)] });
    for (const [id, title, cells] of rows) {
      raw.exec({ sql: "INSERT INTO kept_table_rows (user_id, table_id, row_id, rank, title, cells_json) VALUES ('user', ?, ?, 1, ?, ?)", bind: [tableId, id, title, JSON.stringify(cells)] });
    }
  };
  const amount = { id: "amount", n: 1, type: "number" };
  const when = { id: "when", n: 2, type: "datetime" };
  const mar4 = Date.UTC(2026, 2, 4);
  const jan2 = Date.UTC(2026, 0, 2);
  put("lines", [amount, when], [
    ["l1", "One", { 1: "10", 2: mar4 }],
    ["l2", "Two", { 1: "2.5", 2: jan2 }],
    ["l3", "Three", {}],
  ]);
  const links = { id: "links", n: 1, type: "relation", config: { targetTableId: "lines" } };
  const rollup = (id, aggregation, targetFieldId, stored = false) => ({ id, n: 9, type: "rollup", stored, config: { relationFieldId: "links", aggregation, targetFieldId } });
  const fields = [
    links,
    rollup("sum", "sum", "amount"),
    rollup("titles", "show_original", "title"),
    rollup("empty", "percent_empty", "amount"),
    rollup("latest", "latest", "when"),
    rollup("count", "count", null, true),
  ];
  fields.push({ id: "title", n: 0, type: "title" });
  put("invoices", fields, [["i1", "Invoice", { 1: ["l1", "l2", "l3"] }]]);
  // Titles are read from the related table's fields.
  raw.exec({ sql: "UPDATE kept_tables SET fields_json = ? WHERE user_id = 'user' AND table_id = 'lines'", bind: [JSON.stringify([amount, when, { id: "title", n: 0, type: "title" }])] });

  const rows = readRows(db, [Number(db.exec("SELECT rowid FROM kept_table_rows WHERE row_id = 'i1'")[0].values[0][0])]);
  const values = Object.fromEntries(computedRollupValues(db, "invoices", fields, rows).map((value) => [value.fieldId, value.value]));
  assert.deepEqual(values.sum, { valueType: "number", value: "12.5" });
  assert.deepEqual(values.titles, { valueType: "title", value: ["One", "Two", "Three"] });
  assert.equal(Number(values.empty.value).toFixed(4), "0.3333");
  assert.deepEqual(values.latest, { valueType: "datetime", value: mar4 });
  // Stored ones come with the row from the server.
  assert.equal(values.count, undefined);
});

test("queryTableGroups buckets local rows by status, respects groupOrder, hideEmptyGroups, and perGroupLimit", async () => {
  const sqlite3 = await sqlite3InitModule();
  const raw = new sqlite3.oo1.DB(":memory:", "c");
  registerTableQueryFunctions(sqlite3, raw);
  raw.exec(sqliteSchema);
  const db = {
    user: "user",
    exec(sql, params) {
      const columns = [];
      const values = raw.exec({ sql, bind: params, rowMode: "array", returnValue: "resultRows", columnNames: columns });
      return [{ columns, values }];
    },
  };
  const fields = [
    { id: "title", n: 0, type: "title" },
    {
      id: "status",
      n: 1,
      type: "status",
      name: "Status",
      options: [
        { id: "todo", name: "To do", color: "gray", group: "to_do", rank: "a" },
        { id: "doing", name: "In progress", color: "blue", group: "in_progress", rank: "b" },
        { id: "done", name: "Done", color: "green", group: "complete", rank: "c" },
      ],
    },
  ];
  raw.exec({ sql: "INSERT INTO kept_tables (user_id, table_id, workspace_id, complete, fields_json) VALUES ('user', 't1', 'w', 1, ?)", bind: [JSON.stringify(fields)] });
  const rows = [
    ["r1", 1, "Alpha", { 1: "todo" }],
    ["r2", 2, "Beta", { 1: "todo" }],
    ["r3", 3, "Gamma", { 1: "done" }],
    ["r4", 4, "Delta", {}],
  ];
  for (const [id, rank, title, cells] of rows) {
    raw.exec({ sql: "INSERT INTO kept_table_rows (user_id, table_id, row_id, rank, title, cells_json) VALUES ('user', 't1', ?, ?, ?, ?)", bind: [id, rank, title, JSON.stringify(cells)] });
  }

  const res = queryTableGroups(db, "t1", fields, [], {
    groupByFieldId: "status",
    groupOrder: ["done", "todo"],
    hideEmptyGroups: true,
    perGroupLimit: 1,
  });

  assert.equal(res.groupByFieldId, "status");
  assert.deepEqual(res.groups.map((g) => g.key), ["done", "todo", "__none__"]);
  assert.deepEqual(res.groups.map((g) => g.totalCount), [1, 2, 1]);
  assert.equal(res.groups[1].rows.length, 1);
  assert.equal(res.groups[1].page.hasMore, true);
  assert.equal(res.groups[1].page.nextCursor, "local:1");
});
