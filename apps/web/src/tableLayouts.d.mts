import type { TableCellValue, TableField, TableRow, TableSyncResponse } from "./services";

type TablePerson = TableSyncResponse["people"][number];

export type TableViewType = "grid" | "board" | "list" | "calendar" | "gallery" | "timeline" | "html";
export type GalleryCardSize = "small" | "medium" | "large";
export type CalendarRange = "month" | "week";
export type TimelineScale = "week" | "month" | "quarter";

export const TABLE_VIEW_TYPES: readonly TableViewType[];
export const BOARD_GROUPABLE_TYPES: ReadonlySet<string>;
export const DATE_LAYOUT_TYPES: ReadonlySet<string>;

export function normalizeViewType(raw: unknown): TableViewType;
export function normalizeCardSize(raw: unknown): GalleryCardSize;
export function normalizeCalendarRange(raw: unknown): CalendarRange;
export function normalizeTimelineScale(raw: unknown): TimelineScale;

export function pickBoardGroupField(fields: readonly TableField[], configuredFieldId?: string | null): TableField | null;
export function pickDateField(fields: readonly TableField[], configuredFieldId?: string | null): TableField | null;
export function pickEndDateField(
  fields: readonly TableField[],
  startFieldId?: string | null,
  configuredEndFieldId?: string | null,
): TableField | null;

export type BoardGroup = {
  key: string;
  label: string;
  color: string;
  statusGroup: string | null;
  cellValue: unknown;
  isEmptyGroup: boolean;
  rows: TableRow[];
};

export function groupRowsForBoard(
  rows: readonly TableRow[],
  cellMap: ReadonlyMap<string, TableCellValue>,
  groupField: TableField | null,
  people?: readonly TablePerson[],
  hideEmptyGroups?: boolean,
  groupOrder?: readonly string[],
): BoardGroup[];

export function reorderGroupKeys(
  allKeys: readonly string[],
  draggedKey: string,
  targetKey: string,
  position: "before" | "after",
): string[] | null;

export function beforeRowIdForBoardDrop(
  allRowIds: readonly string[],
  targetColumnRowIds: readonly string[],
  draggedRowId: string,
  targetRowId: string | null,
  position: "before" | "after",
): string | null | undefined;

export function toDayKey(date: Date): string;
export function todayDayKey(now?: Date): string;
export function parseDayKey(dayKey: unknown): Date | null;
export function addDays(dayKey: string, deltaDays: number): string;
export function diffDays(startDay: string, endDay: string): number;

export function dayKeyToEpochMs(dayKey: string): number | null;

export type ParsedDateCell = {
  startDay: string;
  endDay: string;
  spanDays: number;
  startTime: string | null;
  ms: number;
};

export type ParsedDateRange = {
  startDay: string;
  endDay: string;
  spanDays: number;
  startTime: string | null;
  startMs: number;
  endMs: number | null;
};

export function parseDateCell(value: unknown, fieldConfig?: Record<string, unknown>): ParsedDateCell | null;
export function parseDateRangeCells(
  startValue: unknown,
  endValue: unknown,
  startConfig?: Record<string, unknown>,
  endConfig?: Record<string, unknown>,
): ParsedDateRange | null;
export function shiftTimestampMs(value: unknown, deltaDays: number): unknown;
export function resizeRangeMs(
  startMs: number,
  endMs: number | null | undefined,
  edge: "start" | "end",
  deltaDays: number,
): { startMs: number; endMs: number };

export type CalendarDayCell = {
  dayKey: string;
  dayOfMonth: number;
  inMonth: boolean;
};

export function buildCalendarMonth(year: number, monthIndex: number): CalendarDayCell[];
export function buildCalendarWeek(anchorDayKey: string): CalendarDayCell[];

export type CalendarEventInput<TRow = TableRow> = {
  row: TRow;
  startDay: string;
  endDay: string;
  startTime?: string | null;
};

export type CalendarWeekSegment<TRow = TableRow> = {
  row: TRow;
  startDay: string;
  endDay: string;
  startTime: string | null;
  startCol: number;
  endCol: number;
  span: number;
  lane: number;
  continuesBefore: boolean;
  continuesAfter: boolean;
};

export function layoutCalendarWeekEvents<TRow = TableRow>(
  weekDays: readonly CalendarDayCell[],
  events: readonly CalendarEventInput<TRow>[],
): { segments: CalendarWeekSegment<TRow>[]; laneCount: number };

export type TimelineAxis = {
  startDay: string;
  endDay: string;
  totalDays: number;
  dayWidth: number;
  days: Array<{ dayKey: string; dayOfMonth: number; isWeekend: boolean; isMonthStart: boolean }>;
  months: Array<{ key: string; label: string; span: number }>;
};

export function buildTimelineAxis(scale: TimelineScale, anchorDayKey: string): TimelineAxis;
