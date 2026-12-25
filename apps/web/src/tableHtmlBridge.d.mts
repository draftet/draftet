import type { TableCellValue, TableField, TableFilter, TableOrder, TablePerson, TableRow } from "./services";

export const TABLE_BRIDGE_SOURCE: string;
export const DEFAULT_HTML_TABLE_VIEW: string;

export type TableViewBridgeContext = {
  tableId?: string | null;
  viewId?: string | null;
  viewName?: string;
  canEdit?: boolean;
  user?: { id: string; name: string; email?: string } | null;
};

export type FormattedTableField = {
  id: string;
  name: string;
  type: string;
  visible: boolean;
  options: Array<{ id: string; name: string; color: string; group?: string }>;
};

export type FormattedTableRow = Record<string, unknown> & {
  _id: string;
  _createdAt: string | null;
  _updatedAt: string | null;
  _raw: Record<string, unknown>;
};

export function tableViewDocument(html: string, themeCss: string, context?: TableViewBridgeContext): string;

export function formatTableFields(
  fields: readonly TableField[],
  visibilityMap?: Record<string, boolean>,
  toneOf?: (color: string) => string,
): FormattedTableField[];

export function formatTableRows(
  fields: readonly TableField[],
  rows: readonly TableRow[],
  values: readonly TableCellValue[],
  people?: readonly TablePerson[],
): FormattedTableRow[];

export function resolveTableFilter(
  filter: unknown,
  fields: readonly TableField[],
  people?: readonly TablePerson[],
): TableFilter;

export function resolveTableOrderBy(
  orderBy: unknown,
  fields: readonly TableField[],
): TableOrder[] | undefined;

export function resolveRowValues(
  doc: unknown,
  fields: readonly TableField[],
  people?: readonly TablePerson[],
): Array<{ field: TableField; value: unknown }>;
