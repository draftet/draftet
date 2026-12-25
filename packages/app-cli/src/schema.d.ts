/** `color`: a built-in name (`"blue"`) or `"#rrggbb"`; it shows as light or dark as the theme needs. */
export type SelectOptionSpec = string | { name: string; color?: string };

export type StatusOptionSpec = {
  name: string;
  group: "todo" | "in_progress" | "complete";
  color?: string;
};

export interface FieldDef {
  readonly __kind: "field";
  readonly type: string;
  readonly options?: readonly (SelectOptionSpec | StatusOptionSpec)[];
  readonly config?: Record<string, unknown>;
}

export type IndexDirection = "asc" | "desc";

export type BuiltinIndexField = "Name" | "Unique ID" | "Created time" | "Last edited time";

export type IndexFieldSpec<FieldName extends string> =
  | FieldName
  | BuiltinIndexField
  | { field: FieldName | BuiltinIndexField; direction?: IndexDirection };

export interface TableOptions {
  /** Human-readable table title in the workspace UI (defaults to alias). */
  name?: string;
  /** Whether rows have rich document pages (default true; set false for lightweight records/logs). */
  pagesEnabled?: boolean;
}

export interface IndexOptions {
  /** Backfill index in background without making it queryable yet. */
  staged?: boolean;
}

export interface OwnedTableBuilder<FieldName extends string> {
  readonly __kind: "owned_table";
  index(
    name: string,
    fields: readonly [IndexFieldSpec<FieldName>, ...IndexFieldSpec<FieldName>[]],
    options?: IndexOptions,
  ): OwnedTableBuilder<FieldName>;
}

export interface ExternalTableDef {
  readonly __kind: "external_table";
  readonly tableId: string;
}

export interface SchemaDef {
  readonly __kind: "n_schema";
  readonly tables: readonly Record<string, unknown>[];
}

export declare const f: {
  text(config?: Record<string, unknown>): FieldDef;
  number(config?: { format?: string; precision?: number; [key: string]: unknown }): FieldDef;
  boolean(config?: Record<string, unknown>): FieldDef;
  datetime(config?: { dateFormat?: "iso" | "us" | "eu"; includeTime?: boolean; timeZone?: string }): FieldDef;
  select(options: readonly SelectOptionSpec[], config?: Record<string, unknown>): FieldDef;
  multiSelect(options: readonly SelectOptionSpec[], config?: Record<string, unknown>): FieldDef;
  status(options: readonly StatusOptionSpec[], config?: Record<string, unknown>): FieldDef;
  person(config?: { cardinality?: "one" | "many" }): FieldDef;
  file(config?: { cardinality?: "one" | "many" }): FieldDef;
  relation(targetTableAlias: string, config?: { cardinality?: "one" | "many" }): FieldDef;
  relation(config: { targetTableId?: string; targetTableAlias?: string; cardinality?: "one" | "many" }): FieldDef;
  rollup(config: Record<string, unknown>): FieldDef;
  uniqueId(config?: { prefix?: string }): FieldDef;
  createdTime(config?: Record<string, unknown>): FieldDef;
  createdBy(config?: Record<string, unknown>): FieldDef;
  lastEditedTime(config?: Record<string, unknown>): FieldDef;
};

export declare function defineTable<Fields extends Record<string, FieldDef>>(
  fields: Fields,
  options?: TableOptions,
): OwnedTableBuilder<Extract<keyof Fields, string>>;

export declare function externalTable(tableId: string): ExternalTableDef;

export declare function defineSchema(
  tables: Record<string, OwnedTableBuilder<any> | ExternalTableDef>,
): SchemaDef;
