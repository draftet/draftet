import assert from "node:assert/strict";
import test from "node:test";
import {
  buildEpochMs,
  formatDateCellDisplay,
  formatDayKey,
  parseDateText,
  parseTimeText,
  splitEpochMs,
  stepTimeMinutes,
} from "./datePicker.mjs";

test("date text formatting and parsing honor iso, us, and european formats", () => {
  assert.equal(formatDayKey("2026-11-13", "iso"), "2026-11-13");
  assert.equal(formatDayKey("2026-11-13", "us"), "11/13/2026");
  assert.equal(formatDayKey("2026-11-13", "european"), "13/11/2026");

  assert.equal(parseDateText("2026-11-13", "us"), "2026-11-13");
  assert.equal(parseDateText("11/13/2026", "us"), "2026-11-13");
  assert.equal(parseDateText("13/11/2026", "european"), "2026-11-13");
  assert.equal(parseDateText("13.11.2026", "iso"), "2026-11-13");
  assert.equal(parseDateText("02/30/2026", "us"), null);
});

test("time text parsing and 15-minute stepping handle 24h and 12h inputs", () => {
  assert.equal(parseTimeText("15:00"), "15:00");
  assert.equal(parseTimeText("9:30"), "09:30");
  assert.equal(parseTimeText("1800"), "18:00");
  assert.equal(parseTimeText("3:30 pm"), "15:30");
  assert.equal(parseTimeText("12am"), "00:00");
  assert.equal(parseTimeText("25:00"), null);

  assert.equal(stepTimeMinutes("15:00", 15), "15:15");
  assert.equal(stepTimeMinutes("00:00", -15), "23:45");
  assert.equal(stepTimeMinutes("23:45", 30), "00:15");
});

test("date-only columns store UTC midnight epoch ms and never shift across viewer timezones", () => {
  const dateOnlyConfig = { dateFormat: "us", includeTime: false };
  const ms = buildEpochMs("2026-11-13", "", dateOnlyConfig, "America/New_York");
  assert.equal(ms, Date.UTC(2026, 10, 13, 0, 0, 0, 0));

  // Same calendar day whether viewed from New York, Berlin, or Tokyo.
  assert.equal(formatDateCellDisplay(ms, dateOnlyConfig, "America/New_York"), "11/13/2026");
  assert.equal(formatDateCellDisplay(ms, dateOnlyConfig, "Europe/Berlin"), "11/13/2026");
  assert.equal(formatDateCellDisplay(ms, dateOnlyConfig, "Asia/Tokyo"), "11/13/2026");
});

test("timed columns convert between configured timezone and UTC epoch ms", () => {
  const timedConfig = { dateFormat: "us", includeTime: true, timeZone: "Europe/Berlin" };
  // 2026-11-13 15:00 CET (GMT+1) -> 14:00 UTC.
  const ms = buildEpochMs("2026-11-13", "15:00", timedConfig, "Europe/Berlin");
  assert.equal(ms, Date.UTC(2026, 10, 13, 14, 0, 0, 0));
  assert.deepEqual(splitEpochMs(ms, timedConfig, "America/New_York"), {
    dayKey: "2026-11-13",
    time: "15:00",
  });
  assert.equal(formatDateCellDisplay(ms, timedConfig, "America/New_York"), "11/13/2026 15:00");
});
