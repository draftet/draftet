import assert from "node:assert/strict";
import test from "node:test";
import {
  buildViewLink,
  coercePastedCellValue,
  computeGridColumnLayout,
  computeVirtualWindow,
  isCellInRange,
  nextGridCell,
  normalizeCellRange,
  parseTsvClipboard,
  SELECTION_COLUMN_WIDTH,
  serializeRangeToTsv,
  viewIdFromSearch,
} from "./tableGrid.mjs";

test("deep link helpers build and parse ?view= query params", () => {
  const url = buildViewLink("https://app.example.com/", "page-1", "view-42");
  assert.equal(url, "https://app.example.com/p/page-1?view=view-42");
  assert.equal(viewIdFromSearch("?view=view-42&foo=bar"), "view-42");
  assert.equal(viewIdFromSearch("?foo=bar"), null);
  assert.equal(viewIdFromSearch(""), null);
});

test("computeGridColumnLayout computes custom widths and sticky left offsets for frozen columns", () => {
  const fields = [
    { id: "f1", type: "title" },
    { id: "f2", type: "status" },
    { id: "f3", type: "text" },
  ];
  const layout = computeGridColumnLayout(fields, { f1: 260, f2: 140 }, 2, {
    hasGutter: true,
    hasAddField: true,
  });
  assert.equal(layout.frozenCount, 2);
  assert.deepEqual(layout.widths, [260, 140, 170]);
  assert.deepEqual(layout.stickyLeft, [SELECTION_COLUMN_WIDTH, SELECTION_COLUMN_WIDTH + 260, null]);
  assert.equal(layout.gridTemplateColumns, "68px 260px 140px 170px 36px");
});

test("keyboard navigation moves across rows, columns, and wraps on Tab", () => {
  assert.deepEqual(nextGridCell({ rowIndex: 0, colIndex: 0 }, "ArrowRight", false, 3, 2), { rowIndex: 0, colIndex: 1 });
  assert.deepEqual(nextGridCell({ rowIndex: 0, colIndex: 1 }, "Tab", false, 3, 2), { rowIndex: 1, colIndex: 0 });
  assert.deepEqual(nextGridCell({ rowIndex: 1, colIndex: 0 }, "Tab", true, 3, 2), { rowIndex: 0, colIndex: 1 });
  assert.deepEqual(nextGridCell({ rowIndex: 0, colIndex: 0 }, "ArrowUp", false, 3, 2), { rowIndex: 0, colIndex: 0 });
  assert.deepEqual(nextGridCell({ rowIndex: 1, colIndex: 0 }, "End", false, 3, 4), { rowIndex: 1, colIndex: 3 });

  const range = normalizeCellRange({ rowIndex: 2, colIndex: 3 }, { rowIndex: 1, colIndex: 1 });
  assert.deepEqual(range, { minRow: 1, maxRow: 2, minCol: 1, maxCol: 3 });
  assert.equal(isCellInRange(range, 1, 2), true);
  assert.equal(isCellInRange(range, 0, 2), false);
});

test("TSV range serialization and parsing round-trip including tabs, quotes, and option coercion", () => {
  const fields = [
    { id: "title", type: "title" },
    { id: "status", type: "status", options: [{ id: "o1", name: "In progress" }, { id: "o2", name: "Done" }] },
    { id: "done", type: "boolean" },
    { id: "amount", type: "number" },
  ];
  const rows = [{ id: "r1" }, { id: "r2" }];
  const cellMap = new Map([
    ["r1:title", { value: "Fix \"bug\"\tfast" }],
    ["r1:status", { value: "o1" }],
    ["r1:done", { value: true }],
    ["r1:amount", { value: "42.5" }],
    ["r2:title", { value: "Ship it" }],
    ["r2:status", { value: "o2" }],
    ["r2:done", { value: false }],
    ["r2:amount", { value: "100" }],
  ]);

  const tsv = serializeRangeToTsv(rows, fields, { minRow: 0, maxRow: 1, minCol: 0, maxCol: 3 }, cellMap);
  const parsed = parseTsvClipboard(tsv);
  assert.deepEqual(parsed, [
    ["Fix \"bug\"\tfast", "In progress", "true", "42.5"],
    ["Ship it", "Done", "false", "100"],
  ]);

  assert.deepEqual(coercePastedCellValue(fields[1], "in progress"), { ok: true, value: "o1" });
  assert.deepEqual(coercePastedCellValue(fields[2], "yes"), { ok: true, value: true });
  assert.deepEqual(coercePastedCellValue(fields[3], "$12.50"), { ok: true, value: "12.50" });
  assert.deepEqual(coercePastedCellValue({ id: "dt", type: "datetime" }, "2026-12-25"), {
    ok: true,
    value: Date.UTC(2026, 11, 25),
  });
  assert.deepEqual(coercePastedCellValue({ id: "ro", type: "created_time" }, "2026-12-25"), { ok: false });
});

test("computeVirtualWindow computes visible slice and exact spacer padding", () => {
  const sizes = Array.from({ length: 100 }, () => 150);
  const win = computeVirtualWindow(1500, 600, sizes, 2);
  assert.equal(win.start, 8);
  assert.equal(win.end, 16);
  assert.equal(win.padStart, 8 * 150);
  assert.equal(win.padEnd, (100 - 16) * 150);
  assert.equal(win.totalSize, 15000);
});
