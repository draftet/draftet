import type { UserDb } from "./localStore";

export type TableQueryFilter =
  | { operator: "and" | "or"; conditions: TableQueryFilter[] }
  | { fieldId: string; operator: string; value?: unknown };

export type TableQueryOrder = { fieldId: string; direction: "asc" | "desc"; nulls: "first" | "last" };

export type TableQuery = { filter?: TableQueryFilter | null; orderBy?: TableQueryOrder[]; viewId?: string | null };

/** A kept row: `[id, rank, title, createdAt, createdBy, updatedAt, updatedBy, uniqueNumber, cells]`. */
export type KeptTableRow = [string, number | null, string | null, string | null, string | null, string | null, string | null, number | null, Record<string, unknown>];

export type KeptField = { id: string; n: number; type: string; config?: Record<string, unknown>; stored?: boolean; options?: Array<{ id: string; rank: string }> };

export function fieldKind(field: KeptField): string;
export function viewMetadata<Field extends { id: string }>(input: {
  tableId: string;
  viewId: string | null;
  fields: Field[];
  properties: Record<string, unknown> | null;
  taskSource: unknown;
  schemaOwnedByApp?: boolean;
  pagesEnabled?: boolean;
}): {
  tableId: string;
  viewId: string | null;
  taskSource: unknown;
  schemaOwnedByApp: boolean;
  pagesEnabled: boolean;
  fields: Field[];
  viewQuery: { filter: TableQueryFilter | Record<string, never>; orderBy: TableQueryOrder[]; securityFilter: TableQueryFilter | null };
};
export function securedFilter(
  filter: TableQueryFilter | Record<string, never> | null,
  securityFilter: TableQueryFilter | null | undefined,
  actorId: string,
): TableQueryFilter | null;
export function compileFilter(filter: TableQueryFilter | null, fieldsById: Map<string, KeptField>): { sql: string; params: unknown[] };
export function compileOrder(
  orderBy: TableQueryOrder[] | null,
  fieldsById: Map<string, KeptField>,
  viewId: string | null,
  positioned?: boolean,
): { sql: string; params: unknown[]; join: string; joinParams: unknown[]; index: string | null };
export function orderedRowIds(db: UserDb, tableId: string, query?: TableQuery): Int32Array;
export function readRows(db: UserDb, rowIds: ArrayLike<number>): KeptTableRow[];
export function queryTable(db: UserDb, tableId: string, query?: TableQuery, offset?: number, limit?: number): { total: number; rows: KeptTableRow[] };
export function queryTableGroups(
  db: UserDb,
  tableId: string,
  fields: KeptField[],
  people: Array<{ id: string; name?: string; email?: string; accountType?: string }>,
  request?: {
    viewId?: string | null;
    groupByFieldId: string;
    filter?: TableQueryFilter | Record<string, never> | null;
    orderBy?: TableQueryOrder[];
    groupOrder?: string[];
    hideEmptyGroups?: boolean;
    perGroupLimit?: number;
    limit?: number;
  },
): {
  tableId: string;
  viewId: string | null;
  syncedAt: string;
  groupByFieldId: string;
  groups: Array<{
    key: string;
    label: string;
    color: string;
    statusGroup: string | null;
    cellValue: unknown;
    isEmptyGroup: boolean;
    filter: TableQueryFilter;
    totalCount: number;
    rows: Array<Record<string, unknown> & { id: string }>;
    page: { limit: number; hasMore: boolean; nextCursor: string | null };
  }>;
  actors: Array<{ id: string; name: string; email: string }>;
  people: Array<{ id: string; name?: string; email?: string; accountType?: string }>;
  values: Array<{ tableId: string; rowId: string; fieldId: string; type: string; value: unknown; updatedAt: string | null; updatedBy: string | null }>;
  query: { filter: TableQueryFilter | Record<string, never>; orderBy: TableQueryOrder[] };
  fields: KeptField[];
} | null;
export function rowsInQueryShape(
  tableId: string,
  fields: KeptField[],
  rows: KeptTableRow[],
): { rows: Array<Record<string, unknown> & { id: string }>; values: Array<{ tableId: string; rowId: string; fieldId: string; type: string; value: unknown; updatedAt: string | null; updatedBy: string | null }> };
export function computedRollupValues(
  db: UserDb,
  tableId: string,
  fields: KeptField[],
  rows: KeptTableRow[],
): Array<{ tableId: string; rowId: string; fieldId: string; type: string; value: unknown; updatedAt: string | null; updatedBy: string | null }>;
export function normalizeTime(value: unknown): string | null;
export function registerTableQueryFunctions(sqlite3: unknown, db: unknown): void;
