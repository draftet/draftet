import { Schema } from "effect";

/** A value as it comes over the wire, decoded by its schema; editable like a plain object. */
export type Wire<S extends Schema.Top> = Editable<S["Type"]>;

type Editable<T> = unknown extends T
  ? T
  : T extends ReadonlyArray<infer Item>
    ? Array<Editable<Item>>
    : T extends object
      ? { -readonly [Key in keyof T]: Editable<T[Key]> }
      : T;

export type UUID = string;
export type TableName = "block" | "sidebar" | "table_field" | "table_field_option" | "table_cell" | "task_source" | "task_view_source";
export const BlockType = Schema.Literals([
  "page",
  "table",
  "conversation",
  "agent",
  "table_view",
  "database_view",
  "image",
  "file",
  "text",
  "heading_1",
  "heading_2",
  "heading_3",
  "heading_4",
  "bullet_list",
  "numbered_list",
  "todo",
  "quote",
  "code",
  "divider",
  "callout",
  "html",
  "embed",
  "app",
  "app_embed",
]);
export type BlockType = typeof BlockType.Type;

export type Pointer = {
  table: TableName;
  id: UUID;
  workspaceId?: UUID;
};

/** A run of block text with its formatting, as Loro renders it (`LoroText.toDelta()`). */
export const TextSpan = Schema.Struct({
  insert: Schema.String,
  attributes: Schema.optional(Schema.Record(Schema.String, Schema.Unknown)),
});
export type TextSpan = Wire<typeof TextSpan>;

export type SetOperation = {
  command: "set";
  pointer: Pointer;
  path: [];
  args: {
    id: UUID;
    type: BlockType;
    workspace_id?: UUID;
    space_id?: UUID;
    alive?: boolean;
    parent_id?: UUID | null;
    children?: UUID[];
    properties?: Record<string, unknown>;
    /** Base64 Loro snapshot of the block's initial text. */
    textState?: string;
  };
};

export type UpdateOperation = {
  command: "update";
  pointer: Pointer;
  path: string[];
  args: Partial<{
    type: BlockType;
    alive: boolean;
    parent_id: UUID | null;
    children: UUID[];
    properties: Record<string, unknown>;
  }>;
};

export type SetParentOperation = {
  command: "setParent";
  pointer: Pointer;
  path: [];
  args: {
    parentId: UUID;
  };
};

export type ListAfterOperation = {
  command: "listAfter";
  pointer: Pointer;
  path: ["children"];
  args: {
    id: UUID;
    afterId?: UUID;
  };
};

export type ListBeforeOperation = {
  command: "listBefore";
  pointer: Pointer;
  path: ["children"];
  args: {
    id: UUID;
    beforeId?: UUID;
  };
};

export type ListRemoveOperation = {
  command: "listRemove";
  pointer: Pointer;
  path: ["children"];
  args: {
    id: UUID;
  };
};

export type InsertChildrenAfterOperation = {
  command: "insertChildrenAfter";
  pointer: Pointer;
  path: ["children"];
  args: {
    ids: UUID[];
    afterId?: UUID;
  };
};

export type TextUpdateOperation = {
  command: "textUpdate";
  pointer: Pointer;
  path: [];
  args: {
    /** Base64 Loro update with every change the server hasn't confirmed yet. */
    update: string;
  };
};

export type SidebarAddPrivatePageOperation = {
  command: "sidebarAddPrivatePage";
  pointer: Pointer;
  path: [];
  args: {
    itemId: UUID;
    pageBlockId: UUID;
    rank: string;
  };
};

export type SidebarMoveItemOperation = {
  command: "sidebarMoveItem";
  pointer: Pointer;
  path: [];
  args: {
    itemId: UUID;
    rank: string;
  };
};

/** Pins a page the user can see to their Favorites section (or moves it there to `rank`). */
export type SidebarAddFavoriteOperation = {
  command: "sidebarAddFavorite";
  pointer: Pointer;
  path: [];
  args: {
    itemId: UUID;
    pageBlockId: UUID;
    rank: string;
  };
};

/** The order of the user's sidebar sections and the ones they hid, by section key. */
export type SidebarSetLayoutOperation = {
  command: "sidebarSetLayout";
  pointer: Pointer;
  path: [];
  args: SidebarLayout;
};

export type SidebarLayout = { order: string[]; hidden: string[] };

export type SidebarRemoveItemOperation = {
  command: "sidebarRemoveItem";
  pointer: Pointer;
  path: [];
  args: {
    itemId: UUID;
  };
};

export type PageOpenedOperation = {
  command: "pageOpened";
  pointer: Pointer;
  path: [];
  args: {
    openedAt: string;
    deviceId?: string;
  };
};

export const TableFieldType = Schema.Literals([
  "title",
  "text",
  "number",
  "boolean",
  "datetime",
  "select",
  "multi_select",
  "status",
  "person",
  "file",
  "created_time",
  "created_by",
  "last_edited_time",
  "unique_id",
  "relation",
  "rollup",
]);
export type TableFieldType = typeof TableFieldType.Type;
export type TableSystemFieldType = "created_time" | "created_by" | "last_edited_time" | "unique_id";
export type TableUserFieldType = Exclude<TableFieldType, "title" | TableSystemFieldType>;

export const TableDateRange = Schema.Struct({
  start: Schema.Number,
  end: Schema.Number,
});
export type TableDateRange = Wire<typeof TableDateRange>;
/** Unix epoch milliseconds for `datetime` cells. */
export type TableDateValue = number;

export type TableFieldConfig =
  | { type: "title" | "text" | "boolean" | "select" | "multi_select" | "status" | "created_time" | "created_by" | "last_edited_time"; config: Record<string, never> }
  | { type: "unique_id"; config: { prefix: string } }
  | { type: "number"; config: { format: "number" | "percent" | "currency"; precision: number; currency?: string } }
  | { type: "datetime"; config: { dateFormat: "iso" | "us" | "european"; includeTime: boolean; timeZone?: string } }
  | { type: "person"; config: { cardinality: "one" | "many" } }
  | { type: "file"; config: { cardinality: "one" | "many" } }
  | { type: "relation"; config: { targetTableId?: UUID; cardinality: "one" | "many"; twoWayFieldId?: UUID } }
  | { type: "rollup"; config: { relationFieldId?: UUID; targetFieldId?: UUID; aggregation: "show_original" | "show_unique" | "count" | "count_values" | "count_unique" | "count_empty" | "count_not_empty" | "percent_empty" | "percent_not_empty" | "sum" | "avg" | "median" | "min" | "max" | "range" | "earliest" | "latest" | "date_range"; format: "number" | "percent" | "currency"; precision: number; currency?: string } };

const cell = <const Type extends ReadonlyArray<string>, Value extends Schema.Top>(types: Type, value: Value) =>
  Schema.Struct({
    tableId: Schema.String,
    rowId: Schema.String,
    fieldId: Schema.String,
    type: Schema.Literals(types),
    value,
    updatedAt: Schema.String,
    updatedBy: Schema.NullOr(Schema.String),
  });

export const RollupValue = Schema.Struct({
  valueType: TableFieldType,
  value: Schema.NullOr(
    Schema.Union([
      Schema.String,
      Schema.Number,
      Schema.Boolean,
      TableDateRange,
      Schema.Array(Schema.Union([Schema.String, Schema.Number, Schema.Boolean, TableDateRange, Schema.Record(Schema.String, Schema.Unknown)])),
    ]),
  ),
});

export const TableCellValue = Schema.Union([
  cell(["title", "text", "number"], Schema.String),
  cell(["datetime"], Schema.Number),
  cell(["boolean"], Schema.Boolean),
  cell(["select", "status"], Schema.String),
  cell(["multi_select", "person", "file", "relation"], Schema.Array(Schema.String)),
  cell(["created_time", "last_edited_time"], Schema.String),
  cell(["created_by"], Schema.NullOr(Schema.String)),
  cell(["unique_id"], Schema.Struct({ prefix: Schema.String, number: Schema.String })),
  cell(["rollup"], RollupValue),
]);
export type TableCellValue = Wire<typeof TableCellValue>;

export type CreateTableFieldOperation = {
  command: "createTableField";
  pointer: Pointer;
  path: [];
  args: {
    tableId: UUID;
    name: string;
    type: TableUserFieldType;
    rank: string;
    config?: Record<string, unknown>;
  };
};

export type UpdateTableFieldOperation = {
  command: "updateTableField";
  pointer: Pointer;
  path: [];
  args: {
    tableId: UUID;
  } & Partial<{
    name: string;
    config: Record<string, unknown>;
  }>;
};

export type CreateTableRowOperation = {
  command: "createTableRow";
  pointer: Pointer;
  path: [];
  args: {
    tableId: UUID;
    rank?: string;
  };
};

export type DeleteTableRowOperation = {
  command: "deleteTableRow";
  pointer: Pointer;
  path: [];
  args: {
    tableId: UUID;
  };
};

export type RestoreTableRowOperation = {
  command: "restoreTableRow";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID; beforeRowId?: UUID | null };
};

export type DuplicateTableRowOperation = {
  command: "duplicateTableRow";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID; sourceRowId: UUID; beforeRowId?: UUID | null };
};

export type ReorderTableRowOperation = {
  command: "reorderTableRow";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID; viewId: UUID; beforeRowId?: UUID | null };
};

export type MoveTableRowOperation = {
  command: "moveTableRow";
  pointer: Pointer;
  path: [];
  args: { sourceTableId: UUID; targetTableId: UUID; beforeRowId?: UUID | null };
};

export type PermanentlyDeleteTableRowOperation = {
  command: "permanentlyDeleteTableRow";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID };
};

export type ReorderTableFieldOperation = {
  command: "reorderTableField";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID; beforeFieldId?: UUID | null };
};

export type DeleteTableFieldOperation = {
  command: "deleteTableField";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID };
};

export type RestoreTableFieldOperation = {
  command: "restoreTableField";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID };
};

export type PermanentlyDeleteTableFieldOperation = {
  command: "permanentlyDeleteTableField";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID };
};

export type ConvertTableFieldOperation = {
  command: "convertTableField";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID; type: TableUserFieldType; config?: Record<string, unknown> };
};

export type CreateTableFieldOptionOperation = {
  command: "createTableFieldOption";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID; fieldId: UUID; name: string; color?: string; group?: "to_do" | "in_progress" | "complete"; rank: string };
};

export type UpdateTableFieldOptionOperation = {
  command: "updateTableFieldOption";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID; fieldId: UUID } & Partial<{
    name: string;
    color: string;
    group: "to_do" | "in_progress" | "complete";
  }>;
};

export type ReorderTableFieldOptionOperation = {
  command: "reorderTableFieldOption";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID; fieldId: UUID; beforeOptionId?: UUID | null };
};

export type DeleteTableFieldOptionOperation = {
  command: "deleteTableFieldOption";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID; fieldId: UUID };
};

export type RestoreTableFieldOptionOperation = {
  command: "restoreTableFieldOption";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID; fieldId: UUID };
};

export type SetTableCellOperation = {
  command: "setTableCell";
  pointer: Pointer;
  path: [];
  args: {
    tableId: UUID;
    rowId: UUID;
    fieldId: UUID;
    value: string | number | boolean | UUID[] | null;
    /**
     * The value the person saw when they started the edit. If the cell holds another one by now,
     * it stays and the edit is kept as a conflict (`Backend.Tables.CellConflicts`). Without it
     * the cell is set whatever it holds.
     */
    base?: string | number | boolean | UUID[] | null;
    /** The conflict this edit resolves. */
    conflictId?: UUID;
  };
};

export type AddTableRelationOperation = {
  command: "addTableRelation";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID; rowId: UUID; fieldId: UUID; targetRowId: UUID };
};

export type RemoveTableRelationOperation = {
  command: "removeTableRelation";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID; rowId: UUID; fieldId: UUID; targetRowId: UUID };
};

export type SetTableViewFieldVisibilityOperation = {
  command: "setTableViewFieldVisibility";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID; fieldId: UUID; visible: boolean };
};

export type ReorderTableViewFieldOperation = {
  command: "reorderTableViewField";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID; fieldId: UUID; beforeFieldId?: UUID | null };
};

export type CreateTaskSourceOperation = {
  command: "createTaskSource";
  pointer: Pointer;
  path: [];
  args: { tableId: UUID; statusFieldId: UUID; assigneeFieldId: UUID; dueDateFieldId?: UUID | null; parentFieldId?: UUID | null };
};

export type UpdateTaskSourceOperation = {
  command: "updateTaskSource";
  pointer: Pointer;
  path: [];
  args: { statusFieldId?: UUID; assigneeFieldId?: UUID; dueDateFieldId?: UUID | null; parentFieldId?: UUID | null };
};

export type DeleteTaskSourceOperation = {
  command: "deleteTaskSource";
  pointer: Pointer;
  path: [];
  args: Record<string, never>;
};

export type AddTaskViewSourceOperation = {
  command: "addTaskViewSource";
  pointer: Pointer;
  path: [];
  args: { taskSourceId: UUID };
};

export type RemoveTaskViewSourceOperation = {
  command: "removeTaskViewSource";
  pointer: Pointer;
  path: [];
  args: Record<string, never>;
};

export type Operation =
  | SetOperation
  | UpdateOperation
  | SetParentOperation
  | ListAfterOperation
  | ListBeforeOperation
  | ListRemoveOperation
  | InsertChildrenAfterOperation
  | TextUpdateOperation
  | SidebarAddPrivatePageOperation
  | SidebarMoveItemOperation
  | SidebarRemoveItemOperation
  | SidebarAddFavoriteOperation
  | SidebarSetLayoutOperation
  | PageOpenedOperation
  | CreateTableFieldOperation
  | UpdateTableFieldOperation
  | CreateTableRowOperation
  | DeleteTableRowOperation
  | RestoreTableRowOperation
  | DuplicateTableRowOperation
  | ReorderTableRowOperation
  | MoveTableRowOperation
  | PermanentlyDeleteTableRowOperation
  | ReorderTableFieldOperation
  | DeleteTableFieldOperation
  | RestoreTableFieldOperation
  | PermanentlyDeleteTableFieldOperation
  | ConvertTableFieldOperation
  | CreateTableFieldOptionOperation
  | UpdateTableFieldOptionOperation
  | ReorderTableFieldOptionOperation
  | DeleteTableFieldOptionOperation
  | RestoreTableFieldOptionOperation
  | SetTableCellOperation
  | AddTableRelationOperation
  | RemoveTableRelationOperation
  | SetTableViewFieldVisibilityOperation
  | ReorderTableViewFieldOperation
  | CreateTaskSourceOperation
  | UpdateTaskSourceOperation
  | DeleteTaskSourceOperation
  | AddTaskViewSourceOperation
  | RemoveTaskViewSourceOperation;

export type TransactionPayload = {
  id?: UUID;
  clientTransactionId: UUID;
  clientCreatedAt: string;
  clientCommitTimeMs?: number;
  operations: Operation[];
};

export type SubmitTransactionsPayload = {
  requestId: UUID;
  workspaceId: UUID;
  actorId?: UUID;
  deviceId: string;
  transactions: TransactionPayload[];
};

export type AcceptedOperation = {
  index: number;
  command: Operation["command"];
  pointer: Pointer;
  path: string[];
  args: Record<string, unknown>;
};

export type AcceptedTransaction = {
  id: UUID;
  requestId: UUID;
  workspaceId: UUID;
  actorId: UUID | null;
  deviceId?: string | null;
  clientTransactionId?: UUID | null;
  clientCreatedAt?: string | null;
  clientCommitTimeMs: number | null;
  operations: AcceptedOperation[];
};

export type SubmitTransactionsResponse = {
  status: "ok";
  transactions: AcceptedTransaction[];
};

export function blockPointer(id: UUID, workspaceId?: UUID): Pointer {
  return workspaceId ? { table: "block", id, workspaceId } : { table: "block", id };
}

export function nowMs(): number {
  return Date.now();
}
