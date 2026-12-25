import assert from "node:assert/strict";
import test from "node:test";
import {
  TABLE_BRIDGE_SOURCE,
  formatTableFields,
  formatTableRows,
  resolveRowValues,
  resolveTableFilter,
  resolveTableOrderBy,
  tableViewDocument,
} from "./tableHtmlBridge.mjs";

const fields = [
  { id: "f-title", name: "Name", type: "title", options: [] },
  {
    id: "f-status",
    name: "Status",
    type: "status",
    options: [
      { id: "opt-todo", name: "Todo", color: "gray", group: "to_do" },
      { id: "opt-done", name: "Done", color: "green", group: "complete" },
    ],
  },
  {
    id: "f-tags",
    name: "Tags",
    type: "multi_select",
    options: [
      { id: "opt-ui", name: "UI", color: "blue" },
      { id: "opt-api", name: "API", color: "purple" },
    ],
  },
  { id: "f-points", name: "Points", type: "number", options: [] },
  { id: "f-done", name: "Checked", type: "boolean", options: [] },
  { id: "f-owner", name: "Assignee", type: "person", options: [] },
  { id: "f-created", name: "Created", type: "created_time", options: [] },
];

const people = [{ id: "u-1", name: "Alice", email: "alice@example.test" }];

test("tableViewDocument injects window.table bridge and escapes script-breaking JSON", () => {
  const doc = tableViewDocument("<div>hi</div>", "", {
    tableId: "t-1",
    viewId: "v-1",
    viewName: "</script><script>alert(1)</script>",
    canEdit: true,
    user: { id: "u-1", name: "Alice" },
  });
  assert.ok(doc.includes(TABLE_BRIDGE_SOURCE));
  assert.ok(doc.includes("window.table"));
  assert.ok(!doc.includes("</script><script>alert(1)"));
  assert.ok(doc.includes("\\u003c/script>"));
});

test("formatTableRows resolves option names, numbers, booleans, people, and keeps _raw", () => {
  const rows = [{ id: "r-1", text: "Ship HTML view", insertedAt: "2026-12-01T00:00:00Z", updatedAt: "2026-12-02T00:00:00Z" }];
  const values = [
    { rowId: "r-1", fieldId: "f-title", value: "Ship HTML view" },
    { rowId: "r-1", fieldId: "f-status", value: "opt-done" },
    { rowId: "r-1", fieldId: "f-tags", value: ["opt-ui", "opt-api"] },
    { rowId: "r-1", fieldId: "f-points", value: "8" },
    { rowId: "r-1", fieldId: "f-done", value: true },
    { rowId: "r-1", fieldId: "f-owner", value: ["u-1"] },
  ];

  const formatted = formatTableRows(fields, rows, values, people);
  assert.equal(formatted.length, 1);
  assert.equal(formatted[0]._id, "r-1");
  assert.equal(formatted[0].Name, "Ship HTML view");
  assert.equal(formatted[0].Status, "Done");
  assert.deepEqual(formatted[0].Tags, ["UI", "API"]);
  assert.equal(formatted[0].Points, 8);
  assert.equal(formatted[0].Checked, true);
  assert.deepEqual(formatted[0].Assignee, [{ id: "u-1", name: "Alice", email: "alice@example.test" }]);
  assert.equal(formatted[0]._raw["f-status"], "opt-done");

  const meta = formatTableFields(fields, { "f-points": false });
  assert.equal(meta.find((f) => f.id === "f-points")?.visible, false);
  assert.equal(meta.find((f) => f.id === "f-created")?.visible, false);
  assert.equal(meta.find((f) => f.id === "f-status")?.visible, true);
});

test("resolveTableFilter and resolveTableOrderBy translate field and option names to wire IDs", () => {
  const filter = resolveTableFilter(
    {
      operator: "and",
      conditions: [
        { field: "Status", operator: "equals", value: "Done" },
        { field: "Points", operator: "greater_than", value: 3 },
        { field: "Assignee", operator: "contains", value: "alice@example.test" },
      ],
    },
    fields,
    people,
  );
  assert.deepEqual(filter, {
    operator: "and",
    conditions: [
      { fieldId: "f-status", operator: "equals", value: "opt-done" },
      { fieldId: "f-points", operator: "greater_than", value: "3" },
      { fieldId: "f-owner", operator: "contains", value: "u-1" },
    ],
  });

  const orderBy = resolveTableOrderBy([{ field: "Points", direction: "desc" }], fields);
  assert.deepEqual(orderBy, [{ fieldId: "f-points", direction: "desc", nulls: "last" }]);
});

test("resolveRowValues converts friendly writes and rejects read-only or unknown fields", () => {
  const writes = resolveRowValues(
    { Name: "New card", Status: "Todo", Tags: ["UI"], Points: 5, Checked: true, Assignee: ["Alice"] },
    fields,
    people,
  );
  assert.deepEqual(
    writes.map((w) => [w.field.id, w.value]),
    [
      ["f-title", "New card"],
      ["f-status", "opt-todo"],
      ["f-tags", ["opt-ui"]],
      ["f-points", "5"],
      ["f-done", true],
      ["f-owner", ["u-1"]],
    ],
  );

  assert.throws(() => resolveRowValues({ Created: "2026-01-01" }, fields, people), /read-only/);
  assert.throws(() => resolveRowValues({ Missing: "x" }, fields, people), /Unknown table field/);
});

test("formatTableFields gives views the closest built-in color", () => {
  const fields = [{ id: "f", name: "Stage", type: "select", options: [{ id: "o", name: "New", color: "#e11d48" }] }];
  const [field] = formatTableFields(fields, {}, (color) => (color.startsWith("#") ? "red" : color));
  assert.equal(field.options[0].color, "red");
});
