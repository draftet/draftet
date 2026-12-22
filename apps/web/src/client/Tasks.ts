import type { LocalSnapshot } from "db-js";
import { Context, Effect, Layer, Schema } from "effect";
import type { Operation } from "protocol-js";
import { Access } from "./Access";
import { Api } from "./Api";
import { AppState } from "./AppState";
import type { ClientError } from "./errors";
import {
  TaskSubtasksResponse,
  TaskViewResponse,
  TaskViewsReorderResponse,
  TasksResponse,
  type TaskSource,
  type TaskView,
  type TaskViewConfig,
  type TaskViewLayout,
} from "./schema";
import { Tables } from "./Tables";

type Write = Effect.Effect<void, ClientError>;

export type TaskListOptions = {
  viewId?: string | null;
  search?: string;
  cursor?: string | null;
  limit?: number;
  config?: Partial<TaskViewConfig> | null;
};

export type TaskViewInput = {
  name: string;
  icon?: string | null;
  layout: TaskViewLayout;
  config: TaskViewConfig;
};

export type CreateTaskInput = {
  title: string;
  statusOptionId?: string | null;
  assigneeIds?: string[];
  dueDate?: number | null;
};

/** Tasks from the tables used as task sources, per-user custom views, and multi-level sub-tasks. */
export class Tasks extends Context.Service<Tasks, {
  list(workspaceId: string, opts?: TaskListOptions): Effect.Effect<TasksResponse, ClientError>;
  subtasks(workspaceId: string, taskId: string): Effect.Effect<TaskSubtasksResponse, ClientError>;
  createView(workspaceId: string, input: TaskViewInput): Effect.Effect<TaskView, ClientError>;
  updateView(workspaceId: string, viewId: string, input: Partial<TaskViewInput>): Effect.Effect<TaskView, ClientError>;
  deleteView(workspaceId: string, viewId: string): Write;
  reorderViews(workspaceId: string, viewIds: string[]): Effect.Effect<TaskView[], ClientError>;
  addViewSource(data: LocalSnapshot, taskSourceId: string): Write;
  removeViewSource(data: LocalSnapshot, membershipId: string): Write;
  deleteSource(data: LocalSnapshot, sourceId: string): Write;
  /** Makes a table a task source; `"new"` creates the field(s), `""` leaves optional mappings out. */
  convertTable(
    data: LocalSnapshot,
    tableId: string,
    selections: { statusFieldId: string; assigneeFieldId: string; dueDateFieldId: string; parentFieldId?: string },
  ): Write;
  updateSource(
    data: LocalSnapshot,
    sourceId: string,
    tableId: string,
    values: { statusFieldId: string; assigneeFieldId: string; dueDateFieldId: string | null; parentFieldId?: string | null },
  ): Write;
  createTask(data: LocalSnapshot, source: TaskSource, input: CreateTaskInput): Effect.Effect<string, ClientError>;
  createSubtask(data: LocalSnapshot, source: TaskSource, parentTaskId: string, title: string): Effect.Effect<string, ClientError>;
  setTaskStatus(data: LocalSnapshot, source: TaskSource, taskId: string, statusOptionId: string): Write;
}>()("web/client/Tasks") {
  static readonly layer = Layer.effect(
    Tasks,
    Effect.gen(function* () {
      const { app } = yield* AppState;
      const access = yield* Access;
      const api = yield* Api;
      const tables = yield* Tables;

      const pointer = (data: LocalSnapshot, table: "task_source" | "task_view_source", id: string) => ({ table, id, workspaceId: data.workspace.id });

      function buildParentFieldOps(
        workspaceId: string,
        tableId: string,
        selectedId: string | null | undefined,
        rankSeed: number,
        operations: Operation[],
      ): string | null {
        if (!selectedId) return null;
        if (selectedId !== "new") return selectedId;

        const subtasksFieldId = crypto.randomUUID();
        const parentFieldId = crypto.randomUUID();
        operations.push({
          command: "createTableField",
          pointer: { table: "table_field", id: subtasksFieldId, workspaceId },
          path: [],
          args: {
            tableId,
            name: "Sub-tasks",
            type: "relation",
            rank: `a${rankSeed}`,
            config: { targetTableId: tableId, cardinality: "many" },
          },
        });
        operations.push({
          command: "createTableField",
          pointer: { table: "table_field", id: parentFieldId, workspaceId },
          path: [],
          args: {
            tableId,
            name: "Parent task",
            type: "relation",
            rank: `a${rankSeed + 1}`,
            config: { targetTableId: tableId, cardinality: "one", twoWayFieldId: subtasksFieldId },
          },
        });
        return parentFieldId;
      }

      return Tasks.of({
        list: (workspaceId, opts = {}) =>
          Effect.gen(function* () {
            const state = app.getState();
            const actorId = state.auth.actorId;
            const generation = state.authorization.generation;
            const payload = yield* api.json("GET", "/api/tasks", TasksResponse, {
              query: {
                workspaceId,
                viewId: opts.viewId || undefined,
                search: opts.search?.trim() || undefined,
                cursor: opts.cursor || undefined,
                limit: opts.limit ? String(opts.limit) : undefined,
                config: opts.config ? JSON.stringify(opts.config) : undefined,
              },
              failure: "Failed to load tasks",
            });
            if (actorId) yield* access.applyResponse(payload, workspaceId, actorId, generation);
            return payload;
          }),
        subtasks: (workspaceId, taskId) =>
          api.json("GET", `/api/tasks/${encodeURIComponent(taskId)}/subtasks`, TaskSubtasksResponse, {
            query: { workspaceId },
            failure: "Failed to load sub-tasks",
          }),
        createView: (workspaceId, input) =>
          api.json("POST", "/api/tasks/views", TaskViewResponse, {
            body: { workspaceId, ...input },
            failure: "Failed to create task view",
          }).pipe(Effect.map((res) => res.view)),
        updateView: (workspaceId, viewId, input) =>
          api.json("PATCH", `/api/tasks/views/${encodeURIComponent(viewId)}`, TaskViewResponse, {
            body: { workspaceId, ...input },
            failure: "Failed to update task view",
          }).pipe(Effect.map((res) => res.view)),
        deleteView: (workspaceId, viewId) =>
          api.json("DELETE", `/api/tasks/views/${encodeURIComponent(viewId)}`, Schema.Unknown, {
            query: { workspaceId },
            failure: "Failed to delete task view",
          }).pipe(Effect.asVoid),
        reorderViews: (workspaceId, viewIds) =>
          api.json("PUT", "/api/tasks/views/reorder", TaskViewsReorderResponse, {
            body: { workspaceId, viewIds },
            failure: "Failed to reorder task views",
          }).pipe(Effect.map((res) => [...res.views])),
        addViewSource: (data, taskSourceId) =>
          tables.submit(data, [{ command: "addTaskViewSource", pointer: pointer(data, "task_view_source", crypto.randomUUID()), path: [], args: { taskSourceId } }]),
        removeViewSource: (data, membershipId) =>
          tables.submit(data, [{ command: "removeTaskViewSource", pointer: pointer(data, "task_view_source", membershipId), path: [], args: {} }]),
        deleteSource: (data, sourceId) =>
          tables.submit(data, [{ command: "deleteTaskSource", pointer: pointer(data, "task_source", sourceId), path: [], args: {} }]),
        convertTable: (data, tableId, selections) => {
          const operations: Operation[] = [];
          const now = Date.now();
          const field = (selectedId: string, type: "status" | "person" | "datetime", name: string, config: Record<string, unknown>, rankSeed: number) => {
            if (selectedId !== "new") return selectedId;
            const fieldId = crypto.randomUUID();
            operations.push({
              command: "createTableField",
              pointer: { table: "table_field", id: fieldId, workspaceId: data.workspace.id },
              path: [],
              args: { tableId, name, type, rank: `a${rankSeed}`, config },
            });
            return fieldId;
          };
          const statusFieldId = field(selections.statusFieldId, "status", "Status", {}, now);
          const assigneeFieldId = field(selections.assigneeFieldId, "person", "Assignee", { cardinality: "many" }, now + 1);
          const dueDateFieldId = selections.dueDateFieldId === ""
            ? null
            : field(selections.dueDateFieldId, "datetime", "Due date", { dateFormat: "iso", includeTime: false }, now + 2);
          const parentFieldId = buildParentFieldOps(data.workspace.id, tableId, selections.parentFieldId, now + 3, operations);
          operations.push({
            command: "createTaskSource",
            pointer: pointer(data, "task_source", crypto.randomUUID()),
            path: [],
            args: { tableId, statusFieldId, assigneeFieldId, dueDateFieldId, parentFieldId },
          });
          return tables.submit(data, operations);
        },
        updateSource: (data, sourceId, tableId, values) => {
          const operations: Operation[] = [];
          const now = Date.now();
          const parentFieldId = values.parentFieldId === undefined
            ? undefined
            : buildParentFieldOps(data.workspace.id, tableId, values.parentFieldId, now, operations);
          const args: Record<string, unknown> = {
            statusFieldId: values.statusFieldId,
            assigneeFieldId: values.assigneeFieldId,
            dueDateFieldId: values.dueDateFieldId,
          };
          if (parentFieldId !== undefined) args.parentFieldId = parentFieldId;
          operations.push({
            command: "updateTaskSource",
            pointer: pointer(data, "task_source", sourceId),
            path: [],
            args,
          });
          return tables.submit(data, operations);
        },
        createTask: (data, source, input) =>
          Effect.gen(function* () {
            const rowId = crypto.randomUUID();
            const workspaceId = data.workspace.id;
            const operations: Operation[] = [
              {
                command: "createTableRow",
                pointer: { table: "block", id: rowId, workspaceId },
                path: [],
                args: { tableId: source.tableId },
              },
            ];
            const trimmed = input.title.trim();
            if (source.titleFieldId && trimmed) {
              operations.push({
                command: "setTableCell",
                pointer: { table: "table_cell", id: `${rowId}:${source.titleFieldId}`, workspaceId },
                path: [],
                args: { tableId: source.tableId, rowId, fieldId: source.titleFieldId, value: trimmed },
              });
            }
            if (input.statusOptionId) {
              operations.push({
                command: "setTableCell",
                pointer: { table: "table_cell", id: `${rowId}:${source.statusField.id}`, workspaceId },
                path: [],
                args: { tableId: source.tableId, rowId, fieldId: source.statusField.id, value: input.statusOptionId },
              });
            }
            if (input.assigneeIds && input.assigneeIds.length > 0) {
              operations.push({
                command: "setTableCell",
                pointer: { table: "table_cell", id: `${rowId}:${source.assigneeField.id}`, workspaceId },
                path: [],
                args: { tableId: source.tableId, rowId, fieldId: source.assigneeField.id, value: input.assigneeIds },
              });
            }
            if (source.dueDateField && typeof input.dueDate === "number") {
              operations.push({
                command: "setTableCell",
                pointer: { table: "table_cell", id: `${rowId}:${source.dueDateField.id}`, workspaceId },
                path: [],
                args: { tableId: source.tableId, rowId, fieldId: source.dueDateField.id, value: input.dueDate },
              });
            }
            yield* tables.submit(data, operations);
            return rowId;
          }),
        createSubtask: (data, source, parentTaskId, title) =>
          Effect.gen(function* () {
            const parentFieldId = source.parentField?.id;
            const titleFieldId = source.titleFieldId;
            if (!parentFieldId) {
              return yield* Effect.fail(new Error("This task table does not have sub-tasks enabled") as unknown as ClientError);
            }
            const rowId = crypto.randomUUID();
            const workspaceId = data.workspace.id;
            const operations: Operation[] = [
              {
                command: "createTableRow",
                pointer: { table: "block", id: rowId, workspaceId },
                path: [],
                args: { tableId: source.tableId },
              },
            ];
            if (titleFieldId && title.trim()) {
              operations.push({
                command: "setTableCell",
                pointer: { table: "table_cell", id: `${rowId}:${titleFieldId}`, workspaceId },
                path: [],
                args: { tableId: source.tableId, rowId, fieldId: titleFieldId, value: title.trim() },
              });
            }
            operations.push({
              command: "setTableCell",
              pointer: { table: "table_cell", id: `${rowId}:${parentFieldId}`, workspaceId },
              path: [],
              args: { tableId: source.tableId, rowId, fieldId: parentFieldId, value: [parentTaskId] },
            });
            yield* tables.submit(data, operations);
            return rowId;
          }),
        setTaskStatus: (data, source, taskId, statusOptionId) =>
          tables.submit(data, [
            {
              command: "setTableCell",
              pointer: { table: "table_cell", id: `${taskId}:${source.statusField.id}`, workspaceId: data.workspace.id },
              path: [],
              args: {
                tableId: source.tableId,
                rowId: taskId,
                fieldId: source.statusField.id,
                value: statusOptionId,
              },
            },
          ]),
      });
    }),
  );
}
