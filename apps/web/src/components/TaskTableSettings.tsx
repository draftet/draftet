import React from "react";
import type { LocalSnapshot } from "db-js";
import { appIcons } from "../icons";
import { taskService, type TableField, type TableSyncResponse, type TaskSourceField, type TaskSourceSettings } from "../services";
import { AppIcon } from "./AppIcon";
import { Modal } from "./overlays";

/** Turns a table into a task table (`Backend.Tasks`), or configures/disables its task mappings. */
export function TaskTableDialog({ data, table, tableName, onClose, onSaved }: {
  data: LocalSnapshot;
  table: TableSyncResponse;
  tableName: string;
  onClose: () => void;
  onSaved: () => Promise<void>;
}) {
  const settings: TaskSourceSettings = {
    tableId: table.tableId,
    tableName,
    source: table.taskSource,
    fields: table.fields
      .filter((field) => isTaskSourceField(field, table.tableId))
      .map(toTaskSourceField),
  };

  return <Modal backdropClassName="table-task-modal-backdrop" className="table-task-modal" aria-labelledby="table-task-modal-title" onClose={onClose}>
        <div className="table-task-modal-header">
          <strong id="table-task-modal-title">{settings.source ? "Task table settings" : "Turn into task table"}</strong>
          <button type="button" aria-label="Close" onClick={onClose}>
            <AppIcon icon={appIcons.close} size={18} />
          </button>
        </div>
        <TableTaskSettings
          data={data}
          error={null}
          settings={settings}
          onCancel={onClose}
          onSaved={async () => {
            window.dispatchEvent(new CustomEvent("table_changed", { detail: { tableId: table.tableId } }));
            await onSaved();
          }}
        />
      </Modal>;
}

function TableTaskSettings({
  data,
  error,
  settings,
  onCancel,
  onSaved,
}: {
  data: LocalSnapshot;
  error: string | null;
  settings: TaskSourceSettings | null;
  onCancel: () => void;
  onSaved: () => Promise<void>;
}) {
  const statusFields = fieldsOfType(settings, "status");
  const personFields = fieldsOfType(settings, "person");
  const dateFields = fieldsOfType(settings, "datetime");
  const parentFields = fieldsOfType(settings, "relation");
  const [statusFieldId, setStatusFieldId] = React.useState(settings?.source?.statusField.id ?? statusFields[0]?.id ?? "new");
  const [assigneeFieldId, setAssigneeFieldId] = React.useState(settings?.source?.assigneeField.id ?? personFields[0]?.id ?? "new");
  const [dueDateFieldId, setDueDateFieldId] = React.useState(
    settings?.source ? settings.source.dueDateField?.id ?? "" : dateFields[0]?.id ?? "new",
  );
  const [parentFieldId, setParentFieldId] = React.useState(
    settings?.source ? settings.source.parentField?.id ?? "" : parentFields[0]?.id ?? "new",
  );
  const [pending, setPending] = React.useState(false);
  const [submitError, setSubmitError] = React.useState<string | null>(null);

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    if (!settings) return;
    setPending(true);
    setSubmitError(null);
    try {
      if (settings.source) {
        await taskService.updateSource(data, settings.source.id, settings.tableId, {
          statusFieldId,
          assigneeFieldId,
          dueDateFieldId: dueDateFieldId || null,
          parentFieldId: parentFieldId || null,
        });
      } else {
        await taskService.convertTable(data, settings.tableId, {
          statusFieldId,
          assigneeFieldId,
          dueDateFieldId,
          parentFieldId,
        });
      }
      await onSaved();
    } catch (reason) {
      setSubmitError(reason instanceof Error ? reason.message : "Task settings update failed");
    } finally {
      setPending(false);
    }
  }

  async function removeTaskSource() {
    if (!settings?.source) return;
    setPending(true);
    setSubmitError(null);
    try {
      await taskService.deleteSource(data, settings.source.id);
      await onSaved();
    } catch (reason) {
      setSubmitError(reason instanceof Error ? reason.message : "Task settings update failed");
    } finally {
      setPending(false);
    }
  }

  if (!settings) return <div className="table-task-settings-state">{error || "Loading..."}</div>;

  return (
    <form className="table-task-settings" onSubmit={submit}>
      <label>
        <span>Status</span>
        <select value={statusFieldId} onChange={(event) => setStatusFieldId(event.currentTarget.value)}>
          {statusFields.map((field) => <option value={field.id} key={field.id}>{field.name}</option>)}
          {!settings.source && <option value="new">New status field</option>}
        </select>
      </label>
      <label>
        <span>Assignee</span>
        <select value={assigneeFieldId} onChange={(event) => setAssigneeFieldId(event.currentTarget.value)}>
          {personFields.map((field) => <option value={field.id} key={field.id}>{field.name}</option>)}
          {!settings.source && <option value="new">New person field</option>}
        </select>
      </label>
      <label>
        <span>Due date</span>
        <select value={dueDateFieldId} onChange={(event) => setDueDateFieldId(event.currentTarget.value)}>
          <option value="">No due date</option>
          {dateFields.map((field) => <option value={field.id} key={field.id}>{field.name}</option>)}
          {!settings.source && <option value="new">New date field</option>}
        </select>
      </label>
      <label>
        <span>Sub-tasks (parent relation)</span>
        <select value={parentFieldId} onChange={(event) => setParentFieldId(event.currentTarget.value)}>
          <option value="">No sub-tasks</option>
          {parentFields.map((field) => <option value={field.id} key={field.id}>{field.name}</option>)}
          <option value="new">New parent &amp; sub-tasks relation</option>
        </select>
      </label>
      {(submitError || error) && <div className="table-task-settings-error">{submitError || error}</div>}
      <div className="table-task-settings-actions">
        {settings.source && (
          <button className="table-task-remove" type="button" disabled={pending} onClick={() => void removeTaskSource()}>
            Turn back into table
          </button>
        )}
        <button type="button" disabled={pending} onClick={onCancel}>Cancel</button>
        <button type="submit" disabled={pending}>{pending ? "Saving..." : "Save"}</button>
      </div>
    </form>
  );
}

function fieldsOfType(settings: TaskSourceSettings | null, type: TaskSourceField["type"]): TaskSourceField[] {
  return settings?.fields.filter((field) => field.type === type) ?? [];
}

function isTaskSourceField(field: TableField, tableId: string): field is TableField & { type: TaskSourceField["type"] } {
  if (field.type === "status" || field.type === "person" || field.type === "datetime") return true;
  if (field.type === "relation") {
    return field.config.targetTableId === tableId && field.config.cardinality === "one";
  }
  return false;
}

function toTaskSourceField(field: TableField & { type: TaskSourceField["type"] }): TaskSourceField {
  return {
    id: field.id,
    name: field.name,
    type: field.type,
    options: field.options.map((option) => ({
      id: option.id,
      name: option.name,
      color: option.color,
      group: option.group,
    })),
  };
}
