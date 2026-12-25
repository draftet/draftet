import React from "react";
import { colorAttributes } from "../colors.mjs";
import { appIcons } from "../icons";
import { buildEpochMs } from "../datePicker.mjs";
import {
  addDays,
  buildCalendarMonth,
  buildCalendarWeek,
  buildTimelineAxis,
  diffDays,
  layoutCalendarWeekEvents,
  parseDateRangeCells,
  parseDayKey,
  pickDateField,
  pickEndDateField,
  resizeRangeMs,
  shiftTimestampMs,
  todayDayKey,
  type CalendarRange,
  type TimelineScale,
} from "../tableLayouts.mjs";
import { AppIcon } from "./AppIcon";
import { PageIcon } from "./PageIcon";
import {
  rowAccentColor,
  RowPropertyValue,
  rowTitleText,
  type SharedLayoutProps,
} from "./TableLayouts";

const WEEKDAYS = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"];

function formatMonthLabel(year: number, monthIndex: number): string {
  const dt = new Date(Date.UTC(year, monthIndex, 1));
  return dt.toLocaleDateString(undefined, { month: "long", year: "numeric", timeZone: "UTC" });
}

function formatWeekLabel(startDay: string, endDay: string): string {
  const a = parseDayKey(startDay);
  const b = parseDayKey(endDay);
  if (!a || !b) return startDay;
  const startText = a.toLocaleDateString(undefined, { month: "short", day: "numeric", timeZone: "UTC" });
  const endText = b.toLocaleDateString(undefined, { month: "short", day: "numeric", year: "numeric", timeZone: "UTC" });
  return `${startText} – ${endText}`;
}

function makeDefaultTimestamp(dayKey: string, config: Record<string, unknown> | undefined): number {
  return buildEpochMs(dayKey, "09:00", config) ?? Date.parse(`${dayKey}T00:00:00Z`);
}

/** Calendar view: Month / Week grid backed by a Start date column (and optional End date column) with drag-to-reschedule. */
export function CalendarTableView({
  table,
  rows,
  cellMap,
  visibleFields,
  titleField,
  canEditTable,
  canEditRow,
  pending,
  onOpenRow,
  onCreateRow,
  onSetCell,
  hasMore,
  loadingMore,
  onLoadMore,
  dateFieldId,
  endDateFieldId,
  calendarRange,
  onChangeCalendarRange,
}: SharedLayoutProps & {
  dateFieldId: string | null;
  endDateFieldId?: string | null;
  calendarRange: CalendarRange;
  onChangeCalendarRange?: (range: CalendarRange) => void;
}) {
  const dateField = React.useMemo(() => pickDateField(table.fields, dateFieldId), [table.fields, dateFieldId]);
  const endDateField = React.useMemo(
    () => pickEndDateField(table.fields, dateField?.id, endDateFieldId),
    [table.fields, dateField?.id, endDateFieldId],
  );
  const peopleById = React.useMemo(() => new Map((table.people ?? []).map((p) => [p.id, p])), [table.people]);
  const actorsById = React.useMemo(() => new Map((table.actors ?? []).map((a) => [a.id, a])), [table.actors]);
  const extraFields = React.useMemo(
    () =>
      visibleFields
        .filter((f) => f.type !== "title" && f.id !== dateField?.id && f.id !== endDateField?.id)
        .slice(0, 2),
    [visibleFields, dateField?.id, endDateField?.id],
  );
  const today = React.useMemo(() => todayDayKey(), []);
  const [anchorDay, setAnchorDay] = React.useState<string>(() => today);
  const [draggedRowId, setDraggedRowId] = React.useState<string | null>(null);
  const [dragPassThrough, setDragPassThrough] = React.useState(false);
  const [dropDayKey, setDropDayKey] = React.useState<string | null>(null);
  const [addingDayKey, setAddingDayKey] = React.useState<string | null>(null);
  const [draftTitle, setDraftTitle] = React.useState("");
  const [creating, setCreating] = React.useState(false);
  const [unscheduledOpen, setUnscheduledOpen] = React.useState(false);
  const unscheduledRef = React.useRef<HTMLDivElement>(null);
  const dragFrameRef = React.useRef<number | null>(null);

  React.useEffect(() => {
    return () => {
      if (dragFrameRef.current !== null) cancelAnimationFrame(dragFrameRef.current);
    };
  }, []);

  function startDraggingRow(rowId: string, event: React.DragEvent) {
    setDraggedRowId(rowId);
    event.dataTransfer.effectAllowed = "move";
    event.dataTransfer.setData("text/plain", rowId);
    if (dragFrameRef.current !== null) cancelAnimationFrame(dragFrameRef.current);
    dragFrameRef.current = requestAnimationFrame(() => {
      dragFrameRef.current = null;
      setDragPassThrough(true);
    });
  }

  function stopDraggingRow() {
    if (dragFrameRef.current !== null) {
      cancelAnimationFrame(dragFrameRef.current);
      dragFrameRef.current = null;
    }
    setDragPassThrough(false);
    setDraggedRowId(null);
    setDropDayKey(null);
  }

  React.useEffect(() => {
    if (!unscheduledOpen) return;
    const onPointerDown = (event: PointerEvent) => {
      if (unscheduledRef.current?.contains(event.target as Node)) return;
      setUnscheduledOpen(false);
    };
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") setUnscheduledOpen(false);
    };
    window.addEventListener("pointerdown", onPointerDown);
    window.addEventListener("keydown", onKeyDown);
    return () => {
      window.removeEventListener("pointerdown", onPointerDown);
      window.removeEventListener("keydown", onKeyDown);
    };
  }, [unscheduledOpen]);

  const canWriteDate = Boolean(dateField && dateField.type === "datetime");

  const anchorDate = parseDayKey(anchorDay) ?? parseDayKey(today)!;
  const year = anchorDate.getUTCFullYear();
  const monthIndex = anchorDate.getUTCMonth();

  const days = React.useMemo(
    () => (calendarRange === "week" ? buildCalendarWeek(anchorDay) : buildCalendarMonth(year, monthIndex)),
    [calendarRange, anchorDay, year, monthIndex],
  );

  const weeks = React.useMemo(() => {
    const result: Array<typeof days> = [];
    for (let i = 0; i < days.length; i += 7) {
      result.push(days.slice(i, i + 7));
    }
    return result;
  }, [days]);

  const { scheduled, unscheduled } = React.useMemo(() => {
    const items: Array<{ row: typeof rows[number]; startDay: string; endDay: string; startTime: string | null }> = [];
    const noDate: Array<typeof rows[number]> = [];
    if (!dateField) return { scheduled: items, unscheduled: noDate };

    const gridStart = days[0]?.dayKey ?? "";
    const gridEnd = days[days.length - 1]?.dayKey ?? "";

    for (const row of rows) {
      const startVal = cellMap.get(`${row.id}:${dateField.id}`)?.value;
      const endVal = endDateField ? cellMap.get(`${row.id}:${endDateField.id}`)?.value : undefined;
      const parsed = parseDateRangeCells(startVal, endVal, dateField.config, endDateField?.config);
      if (!parsed) {
        noDate.push(row);
        continue;
      }
      if (parsed.endDay < gridStart || parsed.startDay > gridEnd) continue;
      items.push({ row, startDay: parsed.startDay, endDay: parsed.endDay, startTime: parsed.startTime });
    }
    return { scheduled: items, unscheduled: noDate };
  }, [rows, cellMap, dateField, endDateField, days]);

  const weekLayouts = React.useMemo(
    () => weeks.map((weekDays) => ({ weekDays, ...layoutCalendarWeekEvents(weekDays, scheduled) })),
    [weeks, scheduled],
  );

  if (!dateField) {
    return (
      <div className="table-layout-empty">
        Add a <strong>Date</strong> column to plot rows on a calendar.
      </div>
    );
  }

  function stepPeriod(dir: -1 | 1) {
    if (calendarRange === "week") {
      setAnchorDay((cur) => addDays(cur, dir * 7));
    } else {
      const next = new Date(Date.UTC(year, monthIndex + dir, 1));
      setAnchorDay(`${next.getUTCFullYear()}-${String(next.getUTCMonth() + 1).padStart(2, "0")}-01`);
    }
  }

  async function dropOnDay(targetDay: string, rowId: string) {
    if (!canWriteDate || !dateField || !canEditRow(rowId) || pending) return;
    const oldStart = cellMap.get(`${rowId}:${dateField.id}`)?.value;
    const oldEnd = endDateField ? cellMap.get(`${rowId}:${endDateField.id}`)?.value : undefined;
    const parsed = parseDateRangeCells(oldStart, oldEnd, dateField.config, endDateField?.config);
    if (!parsed) {
      await onSetCell(rowId, dateField.id, makeDefaultTimestamp(targetDay, dateField.config));
      return;
    }
    const deltaDays = diffDays(parsed.startDay, targetDay);
    if (deltaDays === 0) return;
    await onSetCell(rowId, dateField.id, shiftTimestampMs(parsed.startMs, deltaDays));
    if (endDateField && parsed.endMs !== null) {
      await onSetCell(rowId, endDateField.id, shiftTimestampMs(parsed.endMs, deltaDays));
    }
  }

  async function createOnDay(dayKey: string) {
    const title = draftTitle.trim();
    if (!title || creating || !dateField) return;
    setCreating(true);
    try {
      const cells = canWriteDate
        ? [{ fieldId: dateField.id, value: makeDefaultTimestamp(dayKey, dateField.config) }]
        : [];
      await onCreateRow(cells, title);
      setDraftTitle("");
      setAddingDayKey(null);
    } finally {
      setCreating(false);
    }
  }

  const headerTitle =
    calendarRange === "week"
      ? formatWeekLabel(days[0].dayKey, days[days.length - 1].dayKey)
      : formatMonthLabel(year, monthIndex);

  return (
    <div className="calendar-view">
      <div className="calendar-toolbar">
        <div className="calendar-toolbar-nav">
          <strong className="calendar-heading">{headerTitle}</strong>
          <div className="calendar-nav-buttons">
            <button type="button" aria-label="Previous" onClick={() => stepPeriod(-1)}>
              <AppIcon icon={appIcons.chevronLeft} size={15} />
            </button>
            <button type="button" onClick={() => setAnchorDay(today)}>
              Today
            </button>
            <button type="button" aria-label="Next" onClick={() => stepPeriod(1)}>
              <AppIcon icon={appIcons.chevronRight} size={15} />
            </button>
          </div>
        </div>
        <div className="calendar-toolbar-right">
          {unscheduled.length > 0 && (
            <div ref={unscheduledRef} className="calendar-unscheduled-menu">
              <button
                type="button"
                className="view-query-button"
                aria-expanded={unscheduledOpen}
                onClick={() => setUnscheduledOpen((open) => !open)}
              >
                <span>No {dateField.name.toLowerCase()}</span>
                <span className="calendar-unscheduled-count">{unscheduled.length}</span>
              </button>
              {unscheduledOpen && (
                <div
                  className="calendar-unscheduled-popover"
                  role="dialog"
                  aria-label={`Items with no ${dateField.name.toLowerCase()}`}
                  data-dragging-out={draggedRowId ? "true" : undefined}
                >
                  <div className="calendar-unscheduled-header">
                    <span className="calendar-unscheduled-label">
                      No {dateField.name.toLowerCase()} ({unscheduled.length})
                    </span>
                    {canWriteDate && <span className="calendar-unscheduled-hint">Drag onto a day</span>}
                  </div>
                  <div className="calendar-unscheduled-list">
                    {unscheduled.map((row) => {
                      const title = rowTitleText(row, cellMap, titleField);
                      const draggable = canWriteDate && canEditRow(row.id) && !pending;
                      return (
                        <button
                          key={row.id}
                          type="button"
                          className="calendar-unscheduled-chip"
                          draggable={draggable}
                          onDragStart={(event) => {
                            if (!draggable) return;
                            startDraggingRow(row.id, event);
                          }}
                          onDragEnd={stopDraggingRow}
                          onClick={() => {
                            setUnscheduledOpen(false);
                            onOpenRow(row.id);
                          }}
                        >
                          <PageIcon value={row.properties.icon} size={13} />
                          <span>{title || "Untitled"}</span>
                        </button>
                      );
                    })}
                  </div>
                </div>
              )}
            </div>
          )}
          <span className="table-layout-muted">
            {endDateField ? `${dateField.name} → ${endDateField.name}` : dateField.name}
          </span>
          {onChangeCalendarRange && (
            <div className="table-layout-segmented" role="radiogroup" aria-label="Calendar range">
              <button
                type="button"
                role="radio"
                aria-checked={calendarRange === "month"}
                className={calendarRange === "month" ? "is-active" : undefined}
                onClick={() => onChangeCalendarRange("month")}
              >
                Month
              </button>
              <button
                type="button"
                role="radio"
                aria-checked={calendarRange === "week"}
                className={calendarRange === "week" ? "is-active" : undefined}
                onClick={() => onChangeCalendarRange("week")}
              >
                Week
              </button>
            </div>
          )}
        </div>
      </div>

      <div className="calendar-weekdays">
        {WEEKDAYS.map((day) => (
          <div key={day} className="calendar-weekday">{day}</div>
        ))}
      </div>

      <div
        className="calendar-weeks"
        data-range={calendarRange}
        data-dragging-any={dragPassThrough ? "true" : undefined}
      >
        {weekLayouts.map(({ weekDays, segments, laneCount }) => {
          const gridTemplateRows =
            laneCount > 0
              ? `30px repeat(${laneCount}, auto) auto minmax(6px, 1fr)`
              : `30px auto minmax(6px, 1fr)`;
          const addingDayIdx = addingDayKey
            ? weekDays.findIndex((day) => day.dayKey === addingDayKey)
            : -1;

          return (
            <div key={weekDays[0].dayKey} className="calendar-week" style={{ gridTemplateRows }}>
              {weekDays.map((day, dayIdx) => {
                const isToday = day.dayKey === today;
                return (
                  <div
                    key={day.dayKey}
                    className="calendar-day-bg"
                    style={{ gridColumn: dayIdx + 1, gridRow: "1 / -1" }}
                    data-today={isToday ? "true" : undefined}
                    data-outside={!day.inMonth && calendarRange === "month" ? "true" : undefined}
                    data-drop-active={dropDayKey === day.dayKey ? "true" : undefined}
                    onDragOver={(event) => {
                      if (!draggedRowId || !canWriteDate || !canEditRow(draggedRowId) || pending) return;
                      event.preventDefault();
                      if (dropDayKey !== day.dayKey) setDropDayKey(day.dayKey);
                    }}
                    onDragLeave={(event) => {
                      if (!event.currentTarget.contains(event.relatedTarget as Node | null)) {
                        setDropDayKey((cur) => (cur === day.dayKey ? null : cur));
                      }
                    }}
                    onDrop={(event) => {
                      event.preventDefault();
                      const rowId = draggedRowId || event.dataTransfer.getData("text/plain");
                      stopDraggingRow();
                      if (rowId) void dropOnDay(day.dayKey, rowId);
                    }}
                  >
                    <div className="calendar-cell-head">
                      {canEditTable && canWriteDate && (
                        <button
                          type="button"
                          className="calendar-day-add"
                          aria-label={`Add item on ${day.dayKey}`}
                          disabled={pending}
                          onClick={() => {
                            setAddingDayKey(day.dayKey);
                            setDraftTitle("");
                          }}
                        >
                          <AppIcon icon={appIcons.plus} size={13} />
                        </button>
                      )}
                      <span className="calendar-day-num">{day.dayOfMonth}</span>
                    </div>
                  </div>
                );
              })}

              {segments.map((seg) => {
                const { row } = seg;
                const title = rowTitleText(row, cellMap, titleField);
                const colored = colorAttributes(rowAccentColor(row, cellMap, table.fields));
                const draggable = canWriteDate && canEditRow(row.id) && !pending;
                const label = title || "Untitled";
                const tooltip = seg.startDay === seg.endDay ? label : `${label} (${seg.startDay} – ${seg.endDay})`;
                return (
                  <button
                    key={`${row.id}-${weekDays[0].dayKey}`}
                    type="button"
                    className="calendar-event"
                    title={tooltip}
                    {...colored}
                    style={{
                      ...colored.style,
                      gridColumn: `${seg.startCol + 1} / span ${seg.span}`,
                      gridRow: seg.lane + 2,
                    }}
                    data-continues-before={seg.continuesBefore ? "true" : undefined}
                    data-continues-after={seg.continuesAfter ? "true" : undefined}
                    data-dragging={draggedRowId === row.id ? "true" : undefined}
                    draggable={draggable}
                    onDragStart={(event) => {
                      if (!draggable) return;
                      startDraggingRow(row.id, event);
                    }}
                    onDragEnd={stopDraggingRow}
                    onClick={() => onOpenRow(row.id)}
                  >
                    <span className="calendar-event-line">
                      {!seg.continuesBefore && seg.startTime && (
                        <span className="calendar-event-time">{seg.startTime}</span>
                      )}
                      <span className="calendar-event-title">{label}</span>
                    </span>
                    {calendarRange === "week" && extraFields.length > 0 && (
                      <span className="calendar-event-meta">
                        {extraFields.map((field) => {
                          const cell = cellMap.get(`${row.id}:${field.id}`);
                          if (field.type !== "boolean" && (!cell || cell.value === null || cell.value === undefined || cell.value === "")) return null;
                          return (
                            <RowPropertyValue
                              key={field.id}
                              field={field}
                              value={cell?.value ?? false}
                              peopleById={peopleById}
                              actorsById={actorsById}
                              compact
                            />
                          );
                        })}
                      </span>
                    )}
                  </button>
                );
              })}

              {addingDayIdx >= 0 && (
                <form
                  className="calendar-inline-new"
                  style={{
                    gridColumn: addingDayIdx + 1,
                    gridRow: laneCount + 2,
                  }}
                  onSubmit={(event) => {
                    event.preventDefault();
                    void createOnDay(weekDays[addingDayIdx].dayKey);
                  }}
                >
                  <input
                    autoFocus
                    placeholder="Title…"
                    aria-label={`New item on ${weekDays[addingDayIdx].dayKey}`}
                    value={draftTitle}
                    disabled={creating || pending}
                    onChange={(event) => setDraftTitle(event.currentTarget.value)}
                    onBlur={() => {
                      if (!draftTitle.trim()) setAddingDayKey(null);
                    }}
                    onKeyDown={(event) => {
                      if (event.key === "Escape") {
                        setAddingDayKey(null);
                        setDraftTitle("");
                      }
                    }}
                  />
                </form>
              )}
            </div>
          );
        })}
      </div>

      {hasMore && (
        <div className="table-layout-load-more">
          <button type="button" disabled={loadingMore} onClick={onLoadMore}>
            {loadingMore ? "Loading…" : "Load more rows"}
          </button>
        </div>
      )}
    </div>
  );
}

type BarDrag = {
  rowId: string;
  mode: "move" | "start" | "end";
  deltaDays: number;
};

/** Timeline (Gantt) view: horizontal bars backed by a Start date column and optional End date column. */
export function TimelineTableView({
  table,
  rows,
  cellMap,
  titleField,
  canEditTable,
  canEditRow,
  pending,
  onOpenRow,
  onCreateRow,
  onSetCell,
  hasMore,
  loadingMore,
  onLoadMore,
  dateFieldId,
  endDateFieldId,
  timelineScale,
  timelineShowTable,
  onChangeTimelineScale,
  onToggleTimelineTable,
}: SharedLayoutProps & {
  dateFieldId: string | null;
  endDateFieldId?: string | null;
  timelineScale: TimelineScale;
  timelineShowTable: boolean;
  onChangeTimelineScale?: (scale: TimelineScale) => void;
  onToggleTimelineTable?: (show: boolean) => void;
}) {
  const dateField = React.useMemo(() => pickDateField(table.fields, dateFieldId), [table.fields, dateFieldId]);
  const endDateField = React.useMemo(
    () => pickEndDateField(table.fields, dateField?.id, endDateFieldId),
    [table.fields, dateField?.id, endDateFieldId],
  );
  const today = React.useMemo(() => todayDayKey(), []);
  const [anchorDay, setAnchorDay] = React.useState<string>(() => today);
  const [barDrag, setBarDrag] = React.useState<BarDrag | null>(null);
  const [creating, setCreating] = React.useState(false);
  const scrollRef = React.useRef<HTMLDivElement>(null);
  const draggedRef = React.useRef(false);

  const canWriteDate = Boolean(dateField && dateField.type === "datetime");
  const axis = React.useMemo(() => buildTimelineAxis(timelineScale, anchorDay), [timelineScale, anchorDay]);
  const todayIndex = diffDays(axis.startDay, today);

  if (!dateField) {
    return (
      <div className="table-layout-empty">
        Add a <strong>Date</strong> column to display rows on a timeline.
      </div>
    );
  }

  function stepAxis(dir: -1 | 1) {
    const step = timelineScale === "week" ? 7 : timelineScale === "quarter" ? 30 : 14;
    setAnchorDay((cur) => addDays(cur, dir * step));
  }

  function startBarPointer(
    rowId: string,
    startMs: number,
    endMs: number | null,
    mode: "move" | "start" | "end",
    event: React.PointerEvent,
  ) {
    if (!canWriteDate || !dateField || !canEditRow(rowId) || pending) return;
    if (mode !== "move" && !endDateField) return;
    event.preventDefault();
    event.stopPropagation();
    const startX = event.clientX;
    let latestDelta = 0;
    draggedRef.current = false;
    setBarDrag({ rowId, mode, deltaDays: 0 });

    const onMove = (moveEvent: PointerEvent) => {
      const dx = moveEvent.clientX - startX;
      if (Math.abs(dx) > 3) draggedRef.current = true;
      const nextDelta = Math.round(dx / axis.dayWidth);
      if (nextDelta !== latestDelta) {
        latestDelta = nextDelta;
        setBarDrag({ rowId, mode, deltaDays: nextDelta });
      }
    };
    const onUp = () => {
      window.removeEventListener("pointermove", onMove);
      window.removeEventListener("pointerup", onUp);
      window.removeEventListener("pointercancel", onUp);
      setBarDrag(null);
      if (latestDelta !== 0) {
        if (mode === "move") {
          void (async () => {
            await onSetCell(rowId, dateField.id, shiftTimestampMs(startMs, latestDelta));
            if (endDateField && endMs !== null) {
              await onSetCell(rowId, endDateField.id, shiftTimestampMs(endMs, latestDelta));
            }
          })();
        } else if (endDateField) {
          const resized = resizeRangeMs(startMs, endMs, mode, latestDelta);
          void (async () => {
            if (mode === "start") {
              await onSetCell(rowId, dateField.id, resized.startMs);
              if (endMs === null) {
                await onSetCell(rowId, endDateField.id, resized.endMs);
              }
            } else {
              await onSetCell(rowId, endDateField.id, resized.endMs);
            }
          })();
        }
      }
    };

    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointerup", onUp);
    window.addEventListener("pointercancel", onUp);
  }

  async function addTimelineRow() {
    if (!canEditTable || creating || pending || !dateField) return;
    setCreating(true);
    try {
      const cells: Array<{ fieldId: string; value: unknown }> = [];
      if (canWriteDate) {
        cells.push({ fieldId: dateField.id, value: makeDefaultTimestamp(today, dateField.config) });
        if (endDateField) {
          cells.push({ fieldId: endDateField.id, value: makeDefaultTimestamp(addDays(today, 2), endDateField.config) });
        }
      }
      await onCreateRow(cells, "New item");
    } finally {
      setCreating(false);
    }
  }

  const totalWidth = axis.totalDays * axis.dayWidth;

  return (
    <div className="timeline-view">
      <div className="calendar-toolbar">
        <div className="calendar-toolbar-nav">
          <div className="calendar-nav-buttons">
            <button type="button" aria-label="Earlier" onClick={() => stepAxis(-1)}>
              <AppIcon icon={appIcons.chevronLeft} size={15} />
            </button>
            <button type="button" onClick={() => setAnchorDay(today)}>
              Today
            </button>
            <button type="button" aria-label="Later" onClick={() => stepAxis(1)}>
              <AppIcon icon={appIcons.chevronRight} size={15} />
            </button>
          </div>
          <span className="table-layout-muted">
            {endDateField ? `${dateField.name} → ${endDateField.name}` : dateField.name}
          </span>
        </div>

        <div className="calendar-toolbar-right">
          {onToggleTimelineTable && (
            <button
              type="button"
              className="view-query-button"
              aria-pressed={timelineShowTable}
              onClick={() => onToggleTimelineTable(!timelineShowTable)}
            >
              <AppIcon icon={appIcons.columns} size={14} />
              <span>Table</span>
            </button>
          )}
          {onChangeTimelineScale && (
            <div className="table-layout-segmented" role="radiogroup" aria-label="Timeline scale">
              {(["week", "month", "quarter"] as const).map((scale) => (
                <button
                  key={scale}
                  type="button"
                  role="radio"
                  aria-checked={timelineScale === scale}
                  className={timelineScale === scale ? "is-active" : undefined}
                  onClick={() => onChangeTimelineScale(scale)}
                >
                  {scale === "week" ? "Week" : scale === "month" ? "Month" : "Quarter"}
                </button>
              ))}
            </div>
          )}
        </div>
      </div>

      <div className="timeline-shell" data-show-table={timelineShowTable ? "true" : undefined}>
        {timelineShowTable && (
          <div className="timeline-sidebar">
            <div className="timeline-sidebar-header">{titleField?.name || "Name"}</div>
            {rows.map((row) => {
              const title = rowTitleText(row, cellMap, titleField);
              return (
                <button
                  key={row.id}
                  type="button"
                  className="timeline-sidebar-row"
                  onClick={() => onOpenRow(row.id)}
                >
                  <PageIcon value={row.properties.icon} size={14} />
                  <span className={title ? undefined : "table-layout-untitled"}>{title || "Untitled"}</span>
                </button>
              );
            })}
            {canEditTable && (
              <button type="button" className="timeline-sidebar-add" disabled={creating || pending} onClick={() => void addTimelineRow()}>
                <AppIcon icon={appIcons.plus} size={14} />
                <span>New</span>
              </button>
            )}
          </div>
        )}

        <div ref={scrollRef} className="timeline-scroll">
          <div className="timeline-canvas" style={{ width: totalWidth }}>
            <div className="timeline-header">
              <div className="timeline-months">
                {axis.months.map((month) => (
                  <div
                    key={month.key}
                    className="timeline-month"
                    style={{ width: month.span * axis.dayWidth }}
                  >
                    {month.label}
                  </div>
                ))}
              </div>
              <div className="timeline-days">
                {axis.days.map((day) => (
                  <div
                    key={day.dayKey}
                    className="timeline-day"
                    data-weekend={day.isWeekend ? "true" : undefined}
                    data-today={day.dayKey === today ? "true" : undefined}
                    style={{ width: axis.dayWidth }}
                  >
                    {timelineScale !== "quarter" || day.dayOfMonth === 1 || day.dayOfMonth % 5 === 0 ? day.dayOfMonth : ""}
                  </div>
                ))}
              </div>
            </div>

            <div className="timeline-body">
              {todayIndex >= 0 && todayIndex < axis.totalDays && (
                <div
                  className="timeline-today-line"
                  style={{ left: todayIndex * axis.dayWidth + axis.dayWidth / 2 }}
                  aria-hidden="true"
                />
              )}

              {rows.map((row) => {
                const startVal = cellMap.get(`${row.id}:${dateField.id}`)?.value;
                const endVal = endDateField ? cellMap.get(`${row.id}:${endDateField.id}`)?.value : undefined;
                const base = parseDateRangeCells(startVal, endVal, dateField.config, endDateField?.config);
                const activeDrag = barDrag?.rowId === row.id ? barDrag : null;

                let previewStart: unknown = startVal;
                let previewEnd: unknown = endVal;
                if (activeDrag && base) {
                  if (activeDrag.mode === "move") {
                    previewStart = shiftTimestampMs(base.startMs, activeDrag.deltaDays);
                    if (endDateField && base.endMs !== null) {
                      previewEnd = shiftTimestampMs(base.endMs, activeDrag.deltaDays);
                    }
                  } else if (endDateField) {
                    const resized = resizeRangeMs(base.startMs, base.endMs, activeDrag.mode, activeDrag.deltaDays);
                    previewStart = resized.startMs;
                    previewEnd = resized.endMs;
                  }
                }

                const parsed = parseDateRangeCells(previewStart, previewEnd, dateField.config, endDateField?.config);
                const title = rowTitleText(row, cellMap, titleField);
                const colored = colorAttributes(rowAccentColor(row, cellMap, table.fields));
                const editable = canWriteDate && canEditRow(row.id) && !pending;
                const resizable = editable && Boolean(endDateField);

                let barStyle: React.CSSProperties | null = null;
                if (parsed) {
                  const startOffset = diffDays(axis.startDay, parsed.startDay);
                  const endOffset = diffDays(axis.startDay, parsed.endDay);
                  if (endOffset >= 0 && startOffset < axis.totalDays) {
                    const left = startOffset * axis.dayWidth;
                    const width = Math.max(axis.dayWidth, parsed.spanDays * axis.dayWidth);
                    barStyle = { left, width };
                  }
                }

                return (
                  <div key={row.id} className="timeline-track">
                    {parsed && base && barStyle ? (
                      <div
                        className="timeline-bar"
                        {...colored}
                        data-dragging={activeDrag ? "true" : undefined}
                        style={{ ...colored.style, ...barStyle }}
                        onPointerDown={(event) => startBarPointer(row.id, base.startMs, base.endMs, "move", event)}
                        onClick={() => {
                          if (draggedRef.current) {
                            draggedRef.current = false;
                            return;
                          }
                          onOpenRow(row.id);
                        }}
                      >
                        {resizable && (
                          <div
                            className="timeline-bar-handle timeline-bar-handle-start"
                            onPointerDown={(event) => startBarPointer(row.id, base.startMs, base.endMs, "start", event)}
                          />
                        )}
                        <span className="timeline-bar-label">{title || "Untitled"}</span>
                        {resizable && (
                          <div
                            className="timeline-bar-handle timeline-bar-handle-end"
                            onPointerDown={(event) => startBarPointer(row.id, base.startMs, base.endMs, "end", event)}
                          />
                        )}
                      </div>
                    ) : (
                      !parsed && editable && (
                        <button
                          type="button"
                          className="timeline-schedule-btn"
                          style={{ left: Math.max(8, todayIndex * axis.dayWidth) }}
                          onClick={() => {
                            void (async () => {
                              await onSetCell(row.id, dateField.id, makeDefaultTimestamp(today, dateField.config));
                              if (endDateField) {
                                await onSetCell(row.id, endDateField.id, makeDefaultTimestamp(addDays(today, 2), endDateField.config));
                              }
                            })();
                          }}
                        >
                          + Schedule {title || "Untitled"}
                        </button>
                      )
                    )}
                  </div>
                );
              })}

              {canEditTable && !timelineShowTable && (
                <div className="timeline-track">
                  <button
                    type="button"
                    className="timeline-schedule-btn"
                    style={{ left: Math.max(8, todayIndex * axis.dayWidth) }}
                    disabled={creating || pending}
                    onClick={() => void addTimelineRow()}
                  >
                    + New item
                  </button>
                </div>
              )}
            </div>
          </div>
        </div>
      </div>

      {hasMore && (
        <div className="table-layout-load-more">
          <button type="button" disabled={loadingMore} onClick={onLoadMore}>
            {loadingMore ? "Loading…" : "Load more rows"}
          </button>
        </div>
      )}
    </div>
  );
}
