import React from "react";
import type { LocalSnapshot } from "db-js";
import { useAppStore } from "../appStore";
import { hasCapability } from "../authorization";
import { appIcons } from "../icons";
import { taskService, type TaskSource, type TasksResponse } from "../services";
import { AppIcon } from "./AppIcon";
import { Modal } from "./overlays";

function lastSourceKey(workspaceId: string): string {
  return `tasks:last-source:${workspaceId}`;
}

function defaultStatusOptionId(source: TaskSource | undefined): string {
  if (!source) return "";
  const todo = source.statusField.options.find((opt) => opt.group === "to_do");
  return todo?.id ?? source.statusField.options[0]?.id ?? "";
}

function parseDateInputToUtcMs(value: string): number | null {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value.trim());
  if (!match) return null;
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  if (!Number.isFinite(year) || !Number.isFinite(month) || !Number.isFinite(day)) return null;
  return Date.UTC(year, month - 1, day);
}

export function CreateTaskModal({
  data,
  onClose,
  onOpenTask,
}: {
  data: LocalSnapshot;
  onClose: () => void;
  onOpenTask: (taskId: string) => void;
}) {
  const actorId = useAppStore((state) => state.auth.actorId);
  const access = useAppStore((state) => state.authorization.access);
  const [loading, setLoading] = React.useState(true);
  const [sources, setSources] = React.useState<TaskSource[]>([]);
  const [members, setMembers] = React.useState<TasksResponse["members"]>([]);
  const [sourceId, setSourceId] = React.useState("");
  const [title, setTitle] = React.useState("");
  const [statusOptionId, setStatusOptionId] = React.useState("");
  const [assigneeId, setAssigneeId] = React.useState("");
  const [dueDateText, setDueDateText] = React.useState("");
  const [saving, setSaving] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  React.useEffect(() => {
    let cancelled = false;
    setLoading(true);
    setError(null);
    void taskService
      .list(data.workspace.id, { limit: 1 })
      .then((res) => {
        if (cancelled) return;
        const latestAccess = useAppStore.getState().authorization.access;
        const editable = res.sources.filter((source) =>
          hasCapability(latestAccess.resources[source.tableId], "edit_content"),
        );
        setSources(editable);
        setMembers(res.members);

        let savedId = "";
        try {
          savedId = window.localStorage.getItem(lastSourceKey(data.workspace.id)) ?? "";
        } catch {
          // Ignore storage errors
        }
        const initialSource = editable.find((s) => s.id === savedId) ?? editable[0];
        if (initialSource) {
          setSourceId(initialSource.id);
          setStatusOptionId(defaultStatusOptionId(initialSource));
        }
      })
      .catch((err) => {
        if (!cancelled) setError(err instanceof Error ? err.message : "Failed to load task tables");
      })
      .finally(() => {
        if (!cancelled) setLoading(false);
      });
    return () => {
      cancelled = true;
    };
  }, [data.workspace.id]);

  const editableSources = React.useMemo(
    () =>
      sources.filter((source) =>
        hasCapability(access.resources[source.tableId], "edit_content"),
      ),
    [sources, access.resources],
  );

  const selectedSource = editableSources.find((s) => s.id === sourceId) ?? editableSources[0];

  function handleSelectSource(nextId: string) {
    setSourceId(nextId);
    const next = editableSources.find((s) => s.id === nextId);
    setStatusOptionId(defaultStatusOptionId(next));
    if (!next?.dueDateField) setDueDateText("");
  }

  async function submit(openAfter: boolean) {
    if (!selectedSource) return;
    if (!title.trim()) {
      setError("Task title is required");
      return;
    }
    setSaving(true);
    setError(null);
    try {
      try {
        window.localStorage.setItem(lastSourceKey(data.workspace.id), selectedSource.id);
      } catch {
        // Ignore storage errors
      }
      const taskId = await taskService.createTask(data, selectedSource, {
        title: title.trim(),
        statusOptionId: statusOptionId || null,
        assigneeIds: assigneeId ? [assigneeId] : [],
        dueDate: selectedSource.dueDateField ? parseDateInputToUtcMs(dueDateText) : null,
      });
      window.dispatchEvent(new CustomEvent("table_changed", { detail: { tableId: selectedSource.tableId } }));
      onClose();
      if (openAfter) onOpenTask(taskId);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to create task");
    } finally {
      setSaving(false);
    }
  }

  return (
    <Modal
      backdropClassName="task-sources-modal-backdrop"
      className="task-view-editor-modal"
      aria-labelledby="create-task-modal-title"
      onClose={onClose}
    >
      <div className="task-view-editor-header">
        <h2 id="create-task-modal-title">New task</h2>
        <button type="button" aria-label="Close" onClick={onClose}>
          <AppIcon icon={appIcons.close} size={16} />
        </button>
      </div>

      {loading ? (
        <div className="task-view-editor-body">
          <div className="task-view-sources-note">Loading task tables…</div>
        </div>
      ) : editableSources.length === 0 ? (
        <>
          <div className="task-view-editor-body">
            <div className="task-view-sources-note">
              No editable task tables found. Turn a table into a task table from its table settings first.
            </div>
            {error && <div className="task-view-editor-error" role="alert">{error}</div>}
          </div>
          <div className="task-view-editor-actions">
            <span className="task-view-actions-spacer" />
            <button type="button" onClick={onClose}>Close</button>
          </div>
        </>
      ) : (
        <form
          className="task-view-editor-form"
          onSubmit={(event) => {
            event.preventDefault();
            void submit(false);
          }}
        >
          <div className="task-view-editor-body">
            <label className="task-view-field">
              <span>Title</span>
              <input
                autoFocus
                type="text"
                placeholder="What needs to be done?"
                value={title}
                onChange={(event) => setTitle(event.currentTarget.value)}
              />
            </label>

            <div className="task-view-grid-2">
              <label className="task-view-field">
                <span>Task table</span>
                <select
                  value={selectedSource?.id ?? ""}
                  onChange={(event) => handleSelectSource(event.currentTarget.value)}
                >
                  {editableSources.map((source) => (
                    <option key={source.id} value={source.id}>
                      {source.tableName}
                    </option>
                  ))}
                </select>
              </label>

              <label className="task-view-field">
                <span>Status</span>
                <select
                  value={statusOptionId}
                  onChange={(event) => setStatusOptionId(event.currentTarget.value)}
                >
                  {(selectedSource?.statusField.options ?? []).map((opt) => (
                    <option key={opt.id} value={opt.id}>
                      {opt.name}
                    </option>
                  ))}
                </select>
              </label>
            </div>

            <div className={selectedSource?.dueDateField ? "task-view-grid-2" : undefined}>
              <label className="task-view-field">
                <span>Assignee</span>
                <select
                  value={assigneeId}
                  onChange={(event) => setAssigneeId(event.currentTarget.value)}
                >
                  <option value="">Unassigned</option>
                  {members.map((member) => (
                    <option key={member.id} value={member.id}>
                      {member.id === actorId ? `${member.name} (you)` : member.name}
                    </option>
                  ))}
                </select>
              </label>

              {selectedSource?.dueDateField && (
                <label className="task-view-field">
                  <span>Due date</span>
                  <input
                    type="date"
                    value={dueDateText}
                    onChange={(event) => setDueDateText(event.currentTarget.value)}
                  />
                </label>
              )}
            </div>

            {error && <div className="task-view-editor-error" role="alert">{error}</div>}
          </div>

          <div className="task-view-editor-actions">
            <span className="task-view-actions-spacer" />
            <button type="button" disabled={saving} onClick={onClose}>Cancel</button>
            <button
              type="button"
              disabled={saving || !title.trim()}
              onClick={() => void submit(true)}
            >
              Create &amp; open
            </button>
            <button type="submit" className="task-view-primary-btn" disabled={saving || !title.trim()}>
              {saving ? "Creating..." : "Create task"}
            </button>
          </div>
        </form>
      )}
    </Modal>
  );
}
