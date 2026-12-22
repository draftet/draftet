// Pure layout helpers for core database views: Board, List, Calendar, Gallery, and Timeline.

export const TABLE_VIEW_TYPES = ["grid", "board", "list", "calendar", "gallery", "timeline", "html"];

export const BOARD_GROUPABLE_TYPES = new Set(["status", "select", "boolean", "person"]);
export const DATE_LAYOUT_TYPES = new Set(["datetime", "created_time", "last_edited_time"]);

const STATUS_GROUP_ORDER = { to_do: 0, in_progress: 1, complete: 2 };

export function normalizeViewType(raw) {
  return TABLE_VIEW_TYPES.includes(raw) ? raw : "grid";
}

export function normalizeCardSize(raw) {
  return raw === "small" || raw === "large" ? raw : "medium";
}

export function normalizeCalendarRange(raw) {
  return raw === "week" ? "week" : "month";
}

export function normalizeTimelineScale(raw) {
  return raw === "week" || raw === "quarter" ? raw : "month";
}

/** Picks the field a Board view groups by: configured field if valid, else Status -> Select -> Boolean -> Person. */
export function pickBoardGroupField(fields, configuredFieldId) {
  const groupable = (fields ?? []).filter((f) => BOARD_GROUPABLE_TYPES.has(f.type));
  if (configuredFieldId) {
    const found = groupable.find((f) => f.id === configuredFieldId);
    if (found) return found;
  }
  return (
    groupable.find((f) => f.type === "status") ??
    groupable.find((f) => f.type === "select") ??
    groupable.find((f) => f.type === "boolean") ??
    groupable.find((f) => f.type === "person") ??
    null
  );
}

/** Picks the date field a Calendar or Timeline view plots: configured field if valid, else first datetime -> created_time. */
export function pickDateField(fields, configuredFieldId) {
  const dateFields = (fields ?? []).filter((f) => DATE_LAYOUT_TYPES.has(f.type));
  if (configuredFieldId) {
    const found = dateFields.find((f) => f.id === configuredFieldId);
    if (found) return found;
  }
  return (
    dateFields.find((f) => f.type === "datetime") ??
    dateFields.find((f) => f.type === "created_time") ??
    dateFields[0] ??
    null
  );
}

/** Picks an optional second `datetime` column used as the range end date in Calendar / Timeline. */
export function pickEndDateField(fields, startFieldId, configuredEndFieldId) {
  if (!configuredEndFieldId || configuredEndFieldId === startFieldId) return null;
  return (fields ?? []).find((f) => f.type === "datetime" && f.id === configuredEndFieldId) ?? null;
}

/** Groups rows into ordered Board columns, with the wire `cellValue` to write when a card is dropped or added there. */
export function groupRowsForBoard(rows, cellMap, groupField, people = [], hideEmptyGroups = false, groupOrder = []) {
  if (!groupField) return [];
  const buckets = new Map();
  const order = [];

  const ensureBucket = (key, meta) => {
    if (!buckets.has(key)) {
      buckets.set(key, { ...meta, key, rows: [] });
      order.push(key);
    }
    return buckets.get(key);
  };

  if (groupField.type === "status" || groupField.type === "select") {
    const options = [...(groupField.options ?? [])];
    if (groupField.type === "status") {
      options.sort((a, b) => {
        const ga = STATUS_GROUP_ORDER[a.group] ?? 99;
        const gb = STATUS_GROUP_ORDER[b.group] ?? 99;
        return ga - gb;
      });
    }
    for (const opt of options) {
      ensureBucket(opt.id, {
        label: opt.name,
        color: opt.color || "gray",
        statusGroup: opt.group ?? null,
        cellValue: opt.id,
        isEmptyGroup: false,
      });
    }
    const noneKey = "__none__";
    for (const row of rows) {
      const val = cellMap.get(`${row.id}:${groupField.id}`)?.value;
      const optId = typeof val === "string" && buckets.has(val) ? val : noneKey;
      if (optId === noneKey) {
        ensureBucket(noneKey, {
          label: `No ${groupField.name}`,
          color: "gray",
          statusGroup: null,
          cellValue: null,
          isEmptyGroup: true,
        }).rows.push(row);
      } else {
        buckets.get(optId).rows.push(row);
      }
    }
  } else if (groupField.type === "boolean") {
    ensureBucket("true", { label: groupField.name, color: "green", statusGroup: null, cellValue: true, isEmptyGroup: false });
    ensureBucket("false", { label: `Not ${groupField.name}`, color: "gray", statusGroup: null, cellValue: false, isEmptyGroup: false });
    for (const row of rows) {
      const val = cellMap.get(`${row.id}:${groupField.id}`)?.value;
      if (val === true) buckets.get("true").rows.push(row);
      else buckets.get("false").rows.push(row);
    }
  } else if (groupField.type === "person") {
    const personById = new Map((people ?? []).map((p) => [p.id, p]));
    for (const p of people ?? []) {
      ensureBucket(p.id, {
        label: p.name || p.email || p.id,
        color: "blue",
        statusGroup: null,
        cellValue: [p.id],
        isEmptyGroup: false,
      });
    }
    for (const row of rows) {
      const val = cellMap.get(`${row.id}:${groupField.id}`)?.value;
      const firstId = Array.isArray(val) && typeof val[0] === "string" ? val[0] : null;
      if (firstId) {
        const p = personById.get(firstId);
        ensureBucket(firstId, {
          label: p?.name || p?.email || firstId,
          color: "blue",
          statusGroup: null,
          cellValue: [firstId],
          isEmptyGroup: false,
        }).rows.push(row);
      } else {
        ensureBucket("__none__", {
          label: "Unassigned",
          color: "gray",
          statusGroup: null,
          cellValue: null,
          isEmptyGroup: true,
        }).rows.push(row);
      }
    }
  }

  let groups = order.map((key) => buckets.get(key));
  if (Array.isArray(groupOrder) && groupOrder.length > 0) {
    const rank = new Map();
    for (let i = 0; i < groupOrder.length; i += 1) {
      if (typeof groupOrder[i] === "string" && !rank.has(groupOrder[i])) {
        rank.set(groupOrder[i], i);
      }
    }
    const ordered = [];
    const rest = [];
    for (const group of groups) {
      if (rank.has(group.key)) ordered.push(group);
      else rest.push(group);
    }
    ordered.sort((a, b) => rank.get(a.key) - rank.get(b.key));
    groups = [...ordered, ...rest];
  }
  return hideEmptyGroups ? groups.filter((g) => g.rows.length > 0) : groups;
}

/** Computes the next ordered list of board group keys after dragging one column before/after another, or null if unchanged. */
export function reorderGroupKeys(allKeys, draggedKey, targetKey, position) {
  if (!draggedKey || !targetKey || draggedKey === targetKey) return null;
  if (!allKeys.includes(draggedKey) || !allKeys.includes(targetKey)) return null;
  const remaining = allKeys.filter((k) => k !== draggedKey);
  const targetIdx = remaining.indexOf(targetKey);
  if (targetIdx === -1) return null;
  const insertAt = position === "before" ? targetIdx : targetIdx + 1;
  const next = [...remaining.slice(0, insertAt), draggedKey, ...remaining.slice(insertAt)];
  if (next.length === allKeys.length && next.every((k, i) => k === allKeys[i])) return null;
  return next;
}

/**
 * Computes `beforeRowId` (in `allRowIds`) for dropping a board card onto a specific card or onto a column's footer.
 * Returns `null` to move to the end of the view, or `undefined` when no reorder is needed.
 */
export function beforeRowIdForBoardDrop(allRowIds, targetColumnRowIds, draggedRowId, targetRowId, position) {
  if (!draggedRowId || !allRowIds.includes(draggedRowId)) return undefined;
  const remainingAll = allRowIds.filter((id) => id !== draggedRowId);
  const remainingCol = targetColumnRowIds.filter((id) => id !== draggedRowId);

  if (targetRowId) {
    if (targetRowId === draggedRowId) return undefined;
    const colIdx = remainingCol.indexOf(targetRowId);
    if (colIdx === -1) return undefined;
    const curColIdx = targetColumnRowIds.indexOf(draggedRowId);
    const desiredColIdx = position === "before" ? colIdx : colIdx + 1;
    if (curColIdx !== -1 && curColIdx === desiredColIdx) return undefined;

    if (position === "before") return targetRowId;
    if (colIdx + 1 < remainingCol.length) return remainingCol[colIdx + 1];
    const allIdx = remainingAll.indexOf(targetRowId);
    if (allIdx === -1) return undefined;
    return allIdx + 1 < remainingAll.length ? remainingAll[allIdx + 1] : null;
  }

  // Dropped on column background/footer: place after the column's last remaining card.
  if (remainingCol.length === 0) return undefined;
  if (targetColumnRowIds[targetColumnRowIds.length - 1] === draggedRowId) return undefined;
  const lastCardId = remainingCol[remainingCol.length - 1];
  const allIdx = remainingAll.indexOf(lastCardId);
  if (allIdx === -1) return undefined;
  return allIdx + 1 < remainingAll.length ? remainingAll[allIdx + 1] : null;
}

// --- Pure UTC-safe YYYY-MM-DD calendar date math ---

export function toDayKey(date) {
  const y = date.getUTCFullYear();
  const m = String(date.getUTCMonth() + 1).padStart(2, "0");
  const d = String(date.getUTCDate()).padStart(2, "0");
  return `${y}-${m}-${d}`;
}

export function todayDayKey(now = new Date()) {
  const y = now.getFullYear();
  const m = String(now.getMonth() + 1).padStart(2, "0");
  const d = String(now.getDate()).padStart(2, "0");
  return `${y}-${m}-${d}`;
}

export function parseDayKey(dayKey) {
  const match = /^(\d{4})-(\d{2})-(\d{2})/.exec(String(dayKey ?? ""));
  if (!match) return null;
  const dt = new Date(Date.UTC(Number(match[1]), Number(match[2]) - 1, Number(match[3])));
  return Number.isNaN(dt.getTime()) ? null : dt;
}

export function addDays(dayKey, deltaDays) {
  const dt = parseDayKey(dayKey);
  if (!dt) return dayKey;
  dt.setUTCDate(dt.getUTCDate() + deltaDays);
  return toDayKey(dt);
}

export function diffDays(startDay, endDay) {
  const a = parseDayKey(startDay);
  const b = parseDayKey(endDay);
  if (!a || !b) return 0;
  return Math.round((b.getTime() - a.getTime()) / 86_400_000);
}

const DAY_MS = 86_400_000;

export function dayKeyToEpochMs(dayKey) {
  const dt = parseDayKey(dayKey);
  return dt ? dt.getTime() : null;
}

function resolveZoneForConfig(fieldConfig) {
  if (fieldConfig?.includeTime !== true) return "UTC";
  if (typeof fieldConfig?.timeZone === "string" && fieldConfig.timeZone) return fieldConfig.timeZone;
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || "UTC";
  } catch {
    return "UTC";
  }
}

function formatMsInZone(ms, timeZone, includeTime) {
  const instant = new Date(ms);
  if (Number.isNaN(instant.getTime())) return null;
  try {
    const parts = new Intl.DateTimeFormat("en-GB", {
      timeZone: timeZone || "UTC",
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
      ...(includeTime ? { hour: "2-digit", minute: "2-digit", hourCycle: "h23" } : {}),
    }).formatToParts(instant);
    const get = (t) => parts.find((p) => p.type === t)?.value;
    const year = get("year");
    const month = get("month");
    const day = get("day");
    if (year && month && day) {
      const hour = get("hour");
      const minute = get("minute");
      return {
        dayKey: `${year}-${month}-${day}`,
        time: includeTime && hour && minute ? `${hour}:${minute}` : null,
      };
    }
  } catch {
    // Fall back to UTC date if timezone is unrecognized.
  }
  return { dayKey: toDayKey(instant), time: null };
}

/** Extracts normalized `{ startDay, endDay, spanDays, startTime, ms }` from an epoch-ms number or ISO string. */
export function parseDateCell(value, fieldConfig = {}) {
  if (value === null || value === undefined || value === "") return null;
  let ms = null;
  if (typeof value === "number" && Number.isFinite(value)) {
    ms = value;
  } else if (typeof value === "string") {
    const parsed = /^\d{4}-\d{2}-\d{2}$/.test(value) ? Date.parse(`${value}T00:00:00Z`) : Date.parse(value);
    if (!Number.isNaN(parsed)) ms = parsed;
  }
  if (ms === null) return null;

  const includeTime = fieldConfig?.includeTime === true;
  const zone = resolveZoneForConfig(fieldConfig);
  const formatted = formatMsInZone(ms, zone, includeTime);
  if (!formatted) return null;
  return {
    startDay: formatted.dayKey,
    endDay: formatted.dayKey,
    spanDays: 1,
    startTime: formatted.time,
    ms,
  };
}

/** Combines a Start date cell and an optional End date cell into a normalized day span. */
export function parseDateRangeCells(startValue, endValue, startConfig = {}, endConfig = {}) {
  const start = parseDateCell(startValue, startConfig);
  if (!start) return null;
  const end = endValue !== null && endValue !== undefined ? parseDateCell(endValue, endConfig) : null;
  const endDay = end && end.startDay >= start.startDay ? end.startDay : start.startDay;
  const spanDays = Math.max(1, diffDays(start.startDay, endDay) + 1);
  return {
    startDay: start.startDay,
    endDay,
    spanDays,
    startTime: start.startTime,
    startMs: start.ms,
    endMs: end ? end.ms : null,
  };
}

/** Shifts a Unix epoch-ms timestamp by `deltaDays`. */
export function shiftTimestampMs(value, deltaDays) {
  if (typeof value !== "number" || !Number.isFinite(value)) return value;
  return value + deltaDays * DAY_MS;
}

/** Resizes a two-column `(startMs, endMs)` range by `deltaDays`, clamping `endMs >= startMs`. */
export function resizeRangeMs(startMs, endMs, edge, deltaDays) {
  const effectiveEnd = typeof endMs === "number" && Number.isFinite(endMs) && endMs >= startMs ? endMs : startMs;
  if (edge === "start") {
    const nextStart = Math.min(startMs + deltaDays * DAY_MS, effectiveEnd);
    return { startMs: nextStart, endMs: effectiveEnd };
  }
  const nextEnd = Math.max(effectiveEnd + deltaDays * DAY_MS, startMs);
  return { startMs, endMs: nextEnd };
}

/** Monday-start calendar month grid (5 or 6 full weeks = 35 or 42 day cells). */
export function buildCalendarMonth(year, monthIndex) {
  const firstOfMonth = new Date(Date.UTC(year, monthIndex, 1));
  const mondayOffset = (firstOfMonth.getUTCDay() + 6) % 7;
  const gridStart = new Date(Date.UTC(year, monthIndex, 1 - mondayOffset));
  const lastOfMonth = new Date(Date.UTC(year, monthIndex + 1, 0));
  const totalNeeded = mondayOffset + lastOfMonth.getUTCDate();
  const cellCount = totalNeeded > 35 ? 42 : 35;

  const days = [];
  for (let i = 0; i < cellCount; i += 1) {
    const dt = new Date(gridStart.getTime());
    dt.setUTCDate(gridStart.getUTCDate() + i);
    days.push({
      dayKey: toDayKey(dt),
      dayOfMonth: dt.getUTCDate(),
      inMonth: dt.getUTCMonth() === monthIndex,
    });
  }
  return days;
}

/** Monday-start 7-day calendar week containing `anchorDayKey`. */
export function buildCalendarWeek(anchorDayKey) {
  const dt = parseDayKey(anchorDayKey) ?? parseDayKey(todayDayKey());
  const mondayOffset = (dt.getUTCDay() + 6) % 7;
  const start = new Date(dt.getTime());
  start.setUTCDate(dt.getUTCDate() - mondayOffset);
  const days = [];
  for (let i = 0; i < 7; i += 1) {
    const cur = new Date(start.getTime());
    cur.setUTCDate(start.getUTCDate() + i);
    days.push({
      dayKey: toDayKey(cur),
      dayOfMonth: cur.getUTCDate(),
      inMonth: cur.getUTCMonth() === dt.getUTCMonth(),
    });
  }
  return days;
}

/**
 * Packs multi-day and single-day events overlapping a 7-day calendar week into
 * non-overlapping horizontal bar lanes, clipping cleanly at week boundaries.
 */
export function layoutCalendarWeekEvents(weekDays, events) {
  if (!Array.isArray(weekDays) || weekDays.length === 0) {
    return { segments: [], laneCount: 0 };
  }
  const weekStart = weekDays[0].dayKey;
  const weekEnd = weekDays[weekDays.length - 1].dayKey;
  const lastCol = weekDays.length - 1;

  const overlapping = [];
  for (let i = 0; i < (events?.length ?? 0); i += 1) {
    const ev = events[i];
    if (!ev || ev.endDay < weekStart || ev.startDay > weekEnd) continue;
    const startCol = Math.max(0, diffDays(weekStart, ev.startDay));
    const endCol = Math.min(lastCol, diffDays(weekStart, ev.endDay));
    overlapping.push({
      row: ev.row,
      startDay: ev.startDay,
      endDay: ev.endDay,
      startTime: ev.startTime ?? null,
      startCol,
      endCol,
      span: endCol - startCol + 1,
      continuesBefore: ev.startDay < weekStart,
      continuesAfter: ev.endDay > weekEnd,
      order: i,
    });
  }

  overlapping.sort((a, b) => a.startCol - b.startCol || b.span - a.span || a.order - b.order);

  const laneEndCols = [];
  const segments = [];
  for (const seg of overlapping) {
    let lane = laneEndCols.findIndex((occupiedEnd) => occupiedEnd < seg.startCol);
    if (lane === -1) {
      lane = laneEndCols.length;
      laneEndCols.push(seg.endCol);
    } else {
      laneEndCols[lane] = seg.endCol;
    }
    segments.push({
      row: seg.row,
      startDay: seg.startDay,
      endDay: seg.endDay,
      startTime: seg.startTime,
      startCol: seg.startCol,
      endCol: seg.endCol,
      span: seg.span,
      lane,
      continuesBefore: seg.continuesBefore,
      continuesAfter: seg.continuesAfter,
    });
  }

  return { segments, laneCount: laneEndCols.length };
}

/** Timeline axis layout for `"week"` / `"month"` / `"quarter"` scales. */
export function buildTimelineAxis(scale, anchorDayKey) {
  const cfg =
    scale === "week"
      ? { before: 7, total: 28, dayWidth: 44 }
      : scale === "quarter"
        ? { before: 21, total: 120, dayWidth: 16 }
        : { before: 14, total: 62, dayWidth: 28 };
  const startDay = addDays(anchorDayKey, -cfg.before);
  const days = [];
  const months = [];
  let currentMonth = null;

  for (let i = 0; i < cfg.total; i += 1) {
    const dayKey = addDays(startDay, i);
    const dt = parseDayKey(dayKey);
    const dow = dt.getUTCDay();
    days.push({
      dayKey,
      dayOfMonth: dt.getUTCDate(),
      isWeekend: dow === 0 || dow === 6,
      isMonthStart: dt.getUTCDate() === 1,
    });
    const monthKey = `${dt.getUTCFullYear()}-${dt.getUTCMonth()}`;
    if (!currentMonth || currentMonth.key !== monthKey) {
      currentMonth = {
        key: monthKey,
        label: dt.toLocaleDateString("en-US", { month: "short", year: "numeric", timeZone: "UTC" }),
        span: 1,
      };
      months.push(currentMonth);
    } else {
      currentMonth.span += 1;
    }
  }

  return {
    startDay,
    endDay: days[days.length - 1].dayKey,
    totalDays: cfg.total,
    dayWidth: cfg.dayWidth,
    days,
    months,
  };
}
