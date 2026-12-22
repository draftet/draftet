import assert from "node:assert/strict";
import test from "node:test";
import {
  addDays,
  beforeRowIdForBoardDrop,
  buildCalendarMonth,
  buildCalendarWeek,
  buildTimelineAxis,
  diffDays,
  groupRowsForBoard,
  layoutCalendarWeekEvents,
  normalizeCalendarRange,
  normalizeCardSize,
  normalizeTimelineScale,
  normalizeViewType,
  parseDateCell,
  parseDateRangeCells,
  pickBoardGroupField,
  pickDateField,
  pickEndDateField,
  reorderGroupKeys,
  resizeRangeMs,
  shiftTimestampMs,
} from "./tableLayouts.mjs";

test("normalizers accept valid layout settings and fall back to defaults", () => {
  assert.equal(normalizeViewType("board"), "board");
  assert.equal(normalizeViewType("timeline"), "timeline");
  assert.equal(normalizeViewType("html"), "html");
  assert.equal(normalizeViewType("unknown"), "grid");

  assert.equal(normalizeCardSize("small"), "small");
  assert.equal(normalizeCardSize("large"), "large");
  assert.equal(normalizeCardSize("huge"), "medium");

  assert.equal(normalizeCalendarRange("week"), "week");
  assert.equal(normalizeCalendarRange("other"), "month");

  assert.equal(normalizeTimelineScale("week"), "week");
  assert.equal(normalizeTimelineScale("quarter"), "quarter");
  assert.equal(normalizeTimelineScale("year"), "month");
});

test("pickBoardGroupField honors configured field and falls back to status -> select -> boolean -> person", () => {
  const fields = [
    { id: "title", type: "title", name: "Name" },
    { id: "person", type: "person", name: "Assignee" },
    { id: "bool", type: "boolean", name: "Approved" },
    { id: "sel", type: "select", name: "Priority" },
    { id: "st", type: "status", name: "Status" },
  ];

  assert.equal(pickBoardGroupField(fields, "sel")?.id, "sel");
  assert.equal(pickBoardGroupField(fields, "title")?.id, "st");
  assert.equal(pickBoardGroupField(fields, null)?.id, "st");
  assert.equal(pickBoardGroupField(fields.slice(0, 4), null)?.id, "sel");
  assert.equal(pickBoardGroupField(fields.slice(0, 3), null)?.id, "bool");
  assert.equal(pickBoardGroupField(fields.slice(0, 2), null)?.id, "person");
  assert.equal(pickBoardGroupField(fields.slice(0, 1), null), null);
});

test("pickDateField prefers configured field then datetime then created_time", () => {
  const fields = [
    { id: "created", type: "created_time", name: "Created" },
    { id: "due", type: "datetime", name: "Due" },
    { id: "launch", type: "datetime", name: "Launch" },
  ];

  assert.equal(pickDateField(fields, "launch")?.id, "launch");
  assert.equal(pickDateField(fields, null)?.id, "due");
  assert.equal(pickDateField([fields[0]], null)?.id, "created");
  assert.equal(pickDateField([], null), null);
});

test("groupRowsForBoard orders status groups, collects unset rows, and respects hideEmptyGroups", () => {
  const statusField = {
    id: "st",
    type: "status",
    name: "Status",
    options: [
      { id: "done", name: "Done", color: "green", group: "complete" },
      { id: "todo", name: "Not started", color: "gray", group: "to_do" },
      { id: "prog", name: "In progress", color: "blue", group: "in_progress" },
    ],
  };
  const rows = [{ id: "r1" }, { id: "r2" }, { id: "r3" }];
  const cellMap = new Map([
    ["r1:st", { value: "todo" }],
    ["r2:st", { value: "done" }],
  ]);

  const allGroups = groupRowsForBoard(rows, cellMap, statusField, [], false);
  assert.deepEqual(
    allGroups.map((g) => [g.key, g.rows.map((r) => r.id), g.cellValue]),
    [
      ["todo", ["r1"], "todo"],
      ["prog", [], "prog"],
      ["done", ["r2"], "done"],
      ["__none__", ["r3"], null],
    ],
  );

  const nonEmpty = groupRowsForBoard(rows, cellMap, statusField, [], true);
  assert.deepEqual(
    nonEmpty.map((g) => g.key),
    ["todo", "done", "__none__"],
  );
});

test("groupRowsForBoard supports boolean and person fields", () => {
  const boolField = { id: "b", type: "boolean", name: "Shipped" };
  const rows = [{ id: "r1" }, { id: "r2" }, { id: "r3" }];
  const boolMap = new Map([
    ["r1:b", { value: true }],
    ["r2:b", { value: false }],
  ]);
  const boolGroups = groupRowsForBoard(rows, boolMap, boolField);
  assert.deepEqual(
    boolGroups.map((g) => [g.key, g.rows.length, g.cellValue]),
    [
      ["true", 1, true],
      ["false", 2, false],
    ],
  );

  const personField = { id: "p", type: "person", name: "Owner" };
  const people = [{ id: "u1", name: "Ada" }];
  const personMap = new Map([["r1:p", { value: ["u1"] }]]);
  const personGroups = groupRowsForBoard(rows.slice(0, 2), personMap, personField, people);
  assert.deepEqual(
    personGroups.map((g) => [g.key, g.label, g.cellValue, g.rows.length]),
    [
      ["u1", "Ada", ["u1"], 1],
      ["__none__", "Unassigned", null, 1],
    ],
  );
});

test("groupRowsForBoard applies per-view groupOrder and appends unlisted groups", () => {
  const statusField = {
    id: "st",
    type: "status",
    name: "Status",
    options: [
      { id: "todo", name: "To do", color: "gray", group: "to_do" },
      { id: "prog", name: "In progress", color: "blue", group: "in_progress" },
      { id: "done", name: "Done", color: "green", group: "complete" },
    ],
  };
  const groups = groupRowsForBoard([], new Map(), statusField, [], false, ["done", "todo"]);
  assert.deepEqual(
    groups.map((g) => g.key),
    ["done", "todo", "prog"],
  );

  assert.deepEqual(reorderGroupKeys(["todo", "prog", "done"], "done", "todo", "before"), ["done", "todo", "prog"]);
  assert.deepEqual(reorderGroupKeys(["todo", "prog", "done"], "todo", "prog", "after"), ["prog", "todo", "done"]);
  assert.equal(reorderGroupKeys(["todo", "prog", "done"], "todo", "prog", "before"), null);
  assert.equal(reorderGroupKeys(["todo", "prog"], "todo", "todo", "before"), null);
});

test("beforeRowIdForBoardDrop computes exact view-order insertion slots for same-column and cross-column drops", () => {
  // Interleaved table rows: todo=[a, c, e], done=[b, d]
  const all = ["a", "b", "c", "d", "e"];
  const todo = ["a", "c", "e"];

  // Same-column: move e before a -> before "a"
  assert.equal(beforeRowIdForBoardDrop(all, todo, "e", "a", "before"), "a");
  // Same-column: move a after c -> before "e" (the next card in todo)
  assert.equal(beforeRowIdForBoardDrop(all, todo, "a", "c", "after"), "e");
  // Same-column: move a after e (last card in todo & view) -> null (end of view)
  assert.equal(beforeRowIdForBoardDrop(all, todo, "a", "e", "after"), null);
  // Same-column no-op: a is already right before c
  assert.equal(beforeRowIdForBoardDrop(all, todo, "a", "c", "before"), undefined);

  // Cross-column: move b (done) after a (todo) -> before "c"
  assert.equal(beforeRowIdForBoardDrop(all, todo, "b", "a", "after"), "c");
  // Cross-column: move d (done) to footer of todo -> after "e" -> null
  assert.equal(beforeRowIdForBoardDrop(all, todo, "d", null, "after"), null);
  // Cross-column: move a (todo) to footer of done=[b, d] -> right after "d", which is before "e"
  assert.equal(beforeRowIdForBoardDrop(all, ["b", "d"], "a", null, "after"), "e");
  // Dropping on empty column needs no reorder (only cell update)
  assert.equal(beforeRowIdForBoardDrop(all, [], "a", null, "after"), undefined);
});

test("epoch-ms parsing, two-column ranges, shifting, and resizing clamp end >= start", () => {
  assert.equal(addDays("2026-12-30", 3), "2027-01-02");
  assert.equal(diffDays("2026-12-01", "2026-12-05"), 4);

  const dec5 = Date.UTC(2026, 11, 5, 0, 0, 0);
  const dec8 = Date.UTC(2026, 11, 8, 0, 0, 0);
  const parsedRange = parseDateRangeCells(dec5, dec8, { includeTime: false }, { includeTime: false });
  assert.equal(parsedRange?.startDay, "2026-12-05");
  assert.equal(parsedRange?.endDay, "2026-12-08");
  assert.equal(parsedRange?.spanDays, 4);

  assert.equal(shiftTimestampMs(dec5, 2), Date.UTC(2026, 11, 7, 0, 0, 0));

  // Resizing start past end clamps to end.
  assert.deepEqual(resizeRangeMs(dec5, dec8, "start", 10), {
    startMs: dec8,
    endMs: dec8,
  });

  // Extending a single-day start backwards keeps end at original start.
  assert.deepEqual(resizeRangeMs(dec5, null, "start", -2), {
    startMs: Date.UTC(2026, 11, 3, 0, 0, 0),
    endMs: dec5,
  });

  // Shrinking end past start clamps to start.
  assert.deepEqual(resizeRangeMs(dec5, dec8, "end", -10), {
    startMs: dec5,
    endMs: dec5,
  });

  // Zoned timed columns resolve dayKey and startTime in the field's timeZone (even crossing UTC midnight).
  const berlinMidnight = parseDateCell(Date.UTC(2026, 10, 13, 23, 30, 0), {
    includeTime: true,
    timeZone: "Europe/Berlin",
  });
  assert.equal(berlinMidnight?.startDay, "2026-11-14");
  assert.equal(berlinMidnight?.startTime, "00:30");

  // pickEndDateField excludes the start field itself.
  const fields = [
    { id: "start", type: "datetime", name: "Start" },
    { id: "end", type: "datetime", name: "End" },
  ];
  assert.equal(pickEndDateField(fields, "start", "end")?.id, "end");
  assert.equal(pickEndDateField(fields, "start", "start"), null);
  assert.equal(pickEndDateField(fields, "start", null), null);
});

test("calendar month, calendar week, and timeline axis generate consistent Monday-aligned spans", () => {
  // Dec 2026 starts on Tuesday -> Monday Nov 30 is first cell, 35 cells total.
  const dec = buildCalendarMonth(2026, 11);
  assert.equal(dec.length, 35);
  assert.equal(dec[0].dayKey, "2026-11-30");
  assert.equal(dec[0].inMonth, false);
  assert.equal(dec[1].dayKey, "2026-12-01");
  assert.equal(dec[1].inMonth, true);

  const week = buildCalendarWeek("2026-12-05"); // Saturday
  assert.equal(week.length, 7);
  assert.equal(week[0].dayKey, "2026-11-30");
  assert.equal(week[6].dayKey, "2026-12-06");

  const axis = buildTimelineAxis("month", "2026-12-05");
  assert.equal(axis.totalDays, 62);
  assert.equal(axis.days.length, 62);
  assert.equal(axis.startDay, "2026-11-21");
  assert.equal(
    axis.months.reduce((sum, m) => sum + m.span, 0),
    axis.totalDays,
  );
});

test("layoutCalendarWeekEvents packs spanning bars into non-overlapping lanes and clips at week boundaries", () => {
  const week1 = buildCalendarWeek("2026-12-03"); // Mon 2026-11-30 .. Sun 2026-12-06
  const week2 = buildCalendarWeek("2026-12-10"); // Mon 2026-12-07 .. Sun 2026-12-13

  const events = [
    { row: { id: "a" }, startDay: "2026-12-01", endDay: "2026-12-04" }, // Tue..Fri
    { row: { id: "b" }, startDay: "2026-12-02", endDay: "2026-12-06" }, // Wed..Sun
    { row: { id: "c" }, startDay: "2026-12-05", endDay: "2026-12-08" }, // Sat..Tue (crosses week)
    { row: { id: "d" }, startDay: "2026-12-09", endDay: "2026-12-12" }, // Wed..Sat (week 2 only)
    { row: { id: "e" }, startDay: "2026-11-28", endDay: "2026-12-01" }, // Sat..Tue (enters from prev week)
  ];

  const layout1 = layoutCalendarWeekEvents(week1, events);
  assert.equal(layout1.laneCount, 2);
  assert.deepEqual(
    layout1.segments.map((s) => ({
      id: s.row.id,
      startCol: s.startCol,
      span: s.span,
      lane: s.lane,
      continuesBefore: s.continuesBefore,
      continuesAfter: s.continuesAfter,
    })),
    [
      { id: "e", startCol: 0, span: 2, lane: 0, continuesBefore: true, continuesAfter: false },
      { id: "a", startCol: 1, span: 4, lane: 1, continuesBefore: false, continuesAfter: false },
      { id: "b", startCol: 2, span: 5, lane: 0, continuesBefore: false, continuesAfter: false },
      { id: "c", startCol: 5, span: 2, lane: 1, continuesBefore: false, continuesAfter: true },
    ],
  );

  const layout2 = layoutCalendarWeekEvents(week2, [
    ...events,
    { row: { id: "long" }, startDay: "2026-12-01", endDay: "2026-12-20" },
  ]);
  assert.equal(layout2.laneCount, 2);
  assert.deepEqual(
    layout2.segments.map((s) => ({
      id: s.row.id,
      startCol: s.startCol,
      span: s.span,
      lane: s.lane,
      continuesBefore: s.continuesBefore,
      continuesAfter: s.continuesAfter,
    })),
    [
      { id: "long", startCol: 0, span: 7, lane: 0, continuesBefore: true, continuesAfter: true },
      { id: "c", startCol: 0, span: 2, lane: 1, continuesBefore: true, continuesAfter: false },
      { id: "d", startCol: 2, span: 4, lane: 1, continuesBefore: false, continuesAfter: false },
    ],
  );
});
