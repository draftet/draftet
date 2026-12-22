export const MIN_COLUMN_WIDTH: number;
export const MAX_COLUMN_WIDTH: number;
export const DEFAULT_COLUMN_WIDTH: number;
export const DEFAULT_TITLE_COLUMN_WIDTH: number;
export const ROW_GUTTER_WIDTH: number;
export const SELECTION_COLUMN_WIDTH: number;
export const ADD_FIELD_COLUMN_WIDTH: number;

export type GridCoord = { rowIndex: number; colIndex: number };
export type GridRange = { minRow: number; maxRow: number; minCol: number; maxCol: number };

export function viewIdFromSearch(search: string): string | null;
export function buildViewLink(origin: string, pageId: string, viewId: string): string;
export function clampColumnWidth(value: unknown): number;
export function normalizeColumnWidths(raw: unknown): Record<string, number>;
export function normalizeFrozenColumns(raw: unknown): number;
export function fieldWidthPx(field: { id: string; type: string }, columnWidths?: Record<string, number>): number;

export function computeGridColumnLayout(
  fields: readonly { id: string; type: string }[],
  columnWidths: Record<string, number>,
  frozenCount: number,
  options?: { hasGutter?: boolean; hasSelection?: boolean; hasAddField?: boolean },
): {
  frozenCount: number;
  useExplicitPx: boolean;
  widths: number[];
  stickyLeft: Array<number | null>;
  totalFrozenWidth: number;
  gridTemplateColumns: string;
};

export function normalizeCellRange(anchor: GridCoord | null, focus: GridCoord | null): GridRange | null;
export function isCellInRange(range: GridRange | null, rowIndex: number, colIndex: number): boolean;
export function nextGridCell(pos: GridCoord, key: string, shiftKey: boolean, rowCount: number, colCount: number): GridCoord | null;

export function serializeCellForCopy(
  field: { id: string; type: string; options?: readonly { id: string; name: string }[] },
  cell: { value: unknown } | undefined,
  context?: {
    people?: readonly { id: string; name: string }[];
    actors?: readonly { id: string; name: string }[];
    relationTitles?: Record<string, string>;
  },
): string;

export function serializeRangeToTsv(
  rows: readonly { id: string }[],
  fields: readonly { id: string; type: string; options?: readonly { id: string; name: string }[] }[],
  range: GridRange | null,
  cellMap: ReadonlyMap<string, { value: unknown }>,
  context?: {
    people?: readonly { id: string; name: string }[];
    actors?: readonly { id: string; name: string }[];
    relationTitles?: Record<string, string>;
  },
): string;

export function parseTsvClipboard(raw: string): string[][];

export function coercePastedCellValue(
  field: { id: string; type: string; options?: readonly { id: string; name: string }[] },
  rawText: string,
  people?: readonly { id: string; name: string }[],
): { ok: true; value: string | number | boolean | string[] | null } | { ok: false };

export function computeVirtualWindow(
  scrollPos: number,
  viewportSize: number,
  itemSizes: readonly number[],
  overscan?: number,
): { start: number; end: number; padStart: number; padEnd: number; totalSize: number };
