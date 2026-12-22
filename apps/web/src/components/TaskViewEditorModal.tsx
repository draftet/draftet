import React from "react";
import { appIcons } from "../icons";
import type { TaskSource, TaskView, TaskViewConfig, TaskViewLayout, TasksResponse } from "../services";
import { AppIcon } from "./AppIcon";
import { Modal } from "./overlays";

type StatusGroup = TaskViewConfig["statusGroups"][number];

const STATUS_GROUP_OPTIONS: readonly { id: StatusGroup; label: string }[] = [
  { id: "to_do", label: "To do" },
  { id: "in_progress", label: "In progress" },
  { id: "complete", label: "Complete" },
];

export const DEFAULT_VIEW_CONFIG: TaskViewConfig = {
  sourceIds: null,
  assignee: "any",
  assigneeIds: [],
  statusGroups: [],
  due: "any",
  subtasks: "nested",
  groupBy: "none",
  sortBy: "updated_at",
  sortDir: "desc",
};

export function countActiveFilters(config: TaskViewConfig): number {
  let count = 0;
  if (config.sourceIds && config.sourceIds.length > 0) count += 1;
  if (config.assignee !== "any") count += 1;
  if (config.statusGroups.length > 0) count += 1;
  if (config.due !== "any") count += 1;
  return count;
}

export function TaskViewEditorModal({
  mode,
  initialView,
  allSources,
  members,
  onClose,
  onSave,
  onSaveAsNew,
  onDelete,
}: {
  mode: "create" | "edit";
  initialView?: TaskView | null;
  allSources: readonly TaskSource[];
  members: TasksResponse["members"];
  onClose: () => void;
  onSave: (input: { name: string; icon: string | null; layout: TaskViewLayout; config: TaskViewConfig }) => Promise<void>;
  onSaveAsNew?: (input: { name: string; icon: string | null; layout: TaskViewLayout; config: TaskViewConfig }) => Promise<void>;
  onDelete?: () => Promise<void>;
}) {
  const [name, setName] = React.useState(mode === "edit" && initialView ? initialView.name : "");
  const [layout, setLayout] = React.useState<TaskViewLayout>(
    mode === "edit" && initialView ? initialView.layout : "list",
  );
  const [config, setConfig] = React.useState<TaskViewConfig>(
    mode === "edit" && initialView ? { ...DEFAULT_VIEW_CONFIG, ...initialView.config } : { ...DEFAULT_VIEW_CONFIG },
  );
  const [sourceScope, setSourceScope] = React.useState<"all" | "selected">(
    mode === "edit" && initialView?.config.sourceIds && initialView.config.sourceIds.length > 0
      ? "selected"
      : "all",
  );
  const [saving, setSaving] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  const selectedSourceIds = config.sourceIds ?? [];

  function toggleStatusGroup(group: StatusGroup) {
    setConfig((cur) => {
      const exists = cur.statusGroups.includes(group);
      return {
        ...cur,
        statusGroups: exists
          ? cur.statusGroups.filter((item) => item !== group)
          : [...cur.statusGroups, group],
      };
    });
  }

  function switchSourceScope(nextScope: "all" | "selected") {
    setSourceScope(nextScope);
    setError(null);
    if (nextScope === "all") {
      setConfig((cur) => ({ ...cur, sourceIds: null }));
    } else {
      setConfig((cur) => ({
        ...cur,
        sourceIds: cur.sourceIds && cur.sourceIds.length > 0 ? cur.sourceIds : allSources.map((s) => s.id),
      }));
    }
  }

  function toggleSource(sourceId: string) {
    setError(null);
    setConfig((cur) => {
      const current = cur.sourceIds ?? [];
      const exists = current.includes(sourceId);
      const next = exists ? current.filter((id) => id !== sourceId) : [...current, sourceId];
      return { ...cur, sourceIds: next };
    });
  }

  function toggleAssigneeId(userId: string) {
    setConfig((cur) => {
      const exists = cur.assigneeIds.includes(userId);
      return {
        ...cur,
        assigneeIds: exists
          ? cur.assigneeIds.filter((id) => id !== userId)
          : [...cur.assigneeIds, userId],
      };
    });
  }

  function validateAndBuild(fallbackName: string) {
    if (sourceScope === "selected" && selectedSourceIds.length === 0) {
      setError("Select at least one task table, or switch to All tables.");
      return null;
    }
    const normalizedConfig: TaskViewConfig = {
      ...config,
      sourceIds: sourceScope === "all" ? null : selectedSourceIds,
    };
    return {
      name: name.trim() || fallbackName,
      icon: initialView?.icon ?? null,
      layout,
      config: normalizedConfig,
    };
  }

  async function handleSubmit(event: React.FormEvent) {
    event.preventDefault();
    if (!name.trim()) {
      setError("View name is required");
      return;
    }
    const payload = validateAndBuild("Untitled view");
    if (!payload) return;

    setSaving(true);
    setError(null);
    try {
      await onSave(payload);
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to save view");
    } finally {
      setSaving(false);
    }
  }

  async function handleSaveAsNew() {
    if (!onSaveAsNew) return;
    const copyName = name.trim() ? `${name.trim()} copy` : "New view";
    const payload = validateAndBuild(copyName);
    if (!payload) return;

    setSaving(true);
    setError(null);
    try {
      await onSaveAsNew({ ...payload, name: copyName });
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to duplicate view");
    } finally {
      setSaving(false);
    }
  }

  async function handleDelete() {
    if (!onDelete) return;
    setSaving(true);
    setError(null);
    try {
      await onDelete();
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to delete view");
    } finally {
      setSaving(false);
    }
  }

  return (
    <Modal
      backdropClassName="task-sources-modal-backdrop"
      className="task-view-editor-modal"
      aria-labelledby="task-view-editor-title"
      onClose={onClose}
    >
      <div className="task-view-editor-header">
        <h2 id="task-view-editor-title">{mode === "create" ? "New task view" : "Edit task view"}</h2>
        <button type="button" aria-label="Close" onClick={onClose}>
          <AppIcon icon={appIcons.close} size={16} />
        </button>
      </div>

      <form className="task-view-editor-form" onSubmit={handleSubmit}>
        <div className="task-view-editor-body">
          <div className="task-view-name-layout-row">
            <label className="task-view-field task-view-name-field">
              <span>Name</span>
              <input
                autoFocus
                type="text"
                maxLength={80}
                placeholder="e.g. My Sprint, Design Board"
                value={name}
                onChange={(event) => setName(event.currentTarget.value)}
              />
            </label>

            <div className="task-view-field">
              <span>Layout</span>
              <div className="task-view-segmented" role="group" aria-label="View layout">
                <button
                  type="button"
                  data-active={layout === "list" || undefined}
                  onClick={() => setLayout("list")}
                >
                  <AppIcon icon={appIcons.listBox} size={14} />
                  List
                </button>
                <button
                  type="button"
                  data-active={layout === "board" || undefined}
                  onClick={() => {
                    setLayout("board");
                    setConfig((cur) => (cur.subtasks === "nested" ? { ...cur, subtasks: "flat" } : cur));
                  }}
                >
                  <AppIcon icon={appIcons.columns} size={14} />
                  Board
                </button>
              </div>
            </div>
          </div>

          <div className="task-view-field">
            <div className="task-view-field-header">
              <span>Status</span>
              <span className="task-view-field-hint">
                {config.statusGroups.length === 0 ? "All statuses" : `${config.statusGroups.length} selected`}
              </span>
            </div>
            <div className="task-view-pills" role="group" aria-label="Status groups">
              {STATUS_GROUP_OPTIONS.map((opt) => {
                const active = config.statusGroups.includes(opt.id);
                return (
                  <button
                    key={opt.id}
                    type="button"
                    data-active={active || undefined}
                    aria-pressed={active}
                    onClick={() => toggleStatusGroup(opt.id)}
                  >
                    <span className="task-completion" data-group={opt.id} aria-hidden="true">
                      {opt.id === "complete" && <AppIcon icon={appIcons.check} size={9} />}
                    </span>
                    {opt.label}
                  </button>
                );
              })}
            </div>
          </div>

          <div className="task-view-grid-2">
            <label className="task-view-field">
              <span>Assignee</span>
              <select
                value={config.assignee}
                onChange={(event) =>
                  setConfig((cur) => ({
                    ...cur,
                    assignee: event.currentTarget.value as TaskViewConfig["assignee"],
                  }))
                }
              >
                <option value="any">Anyone</option>
                <option value="me">Assigned to me</option>
                <option value="unassigned">Unassigned</option>
                <option value="specific">Specific people</option>
              </select>
            </label>

            <label className="task-view-field">
              <span>Due date</span>
              <select
                value={config.due}
                onChange={(event) =>
                  setConfig((cur) => ({
                    ...cur,
                    due: event.currentTarget.value as TaskViewConfig["due"],
                  }))
                }
              >
                <option value="any">Any</option>
                <option value="overdue">Overdue</option>
                <option value="today">Due today</option>
                <option value="next_7_days">Next 7 days</option>
                <option value="has_due">Has due date</option>
                <option value="no_due">No due date</option>
              </select>
            </label>
          </div>

          {config.assignee === "specific" && (
            <div className="task-view-field">
              <span>People</span>
              <div className="task-view-checklist">
                {members.map((member) => (
                  <label key={member.id} className="task-view-check">
                    <input
                      type="checkbox"
                      checked={config.assigneeIds.includes(member.id)}
                      onChange={() => toggleAssigneeId(member.id)}
                    />
                    <span>{member.name}</span>
                  </label>
                ))}
              </div>
            </div>
          )}

          <div className="task-view-grid-2">
            <label className="task-view-field">
              <span>Sub-tasks</span>
              <select
                value={config.subtasks}
                onChange={(event) =>
                  setConfig((cur) => ({
                    ...cur,
                    subtasks: event.currentTarget.value as TaskViewConfig["subtasks"],
                  }))
                }
              >
                {layout === "list" && <option value="nested">Nested tree</option>}
                <option value="flat">Flat (all levels)</option>
                <option value="top_level_only">Top-level only</option>
              </select>
            </label>

            {layout === "list" ? (
              <label className="task-view-field">
                <span>Group by</span>
                <select
                  value={config.groupBy}
                  onChange={(event) =>
                    setConfig((cur) => ({
                      ...cur,
                      groupBy: event.currentTarget.value as TaskViewConfig["groupBy"],
                    }))
                  }
                >
                  <option value="none">None</option>
                  <option value="status_group">Status</option>
                  <option value="source">Task table</option>
                  <option value="due_bucket">Due date</option>
                  <option value="assignee">Assignee</option>
                </select>
              </label>
            ) : (
              <div className="task-view-field">
                <span>Columns</span>
                <div className="task-view-static-value">Status group</div>
              </div>
            )}
          </div>

          <div className="task-view-grid-2">
            <label className="task-view-field">
              <span>Sort by</span>
              <select
                value={config.sortBy}
                onChange={(event) =>
                  setConfig((cur) => ({
                    ...cur,
                    sortBy: event.currentTarget.value as TaskViewConfig["sortBy"],
                  }))
                }
              >
                <option value="updated_at">Last updated</option>
                <option value="due_date">Due date</option>
                <option value="title">Title</option>
                <option value="status">Status</option>
              </select>
            </label>

            <label className="task-view-field">
              <span>Order</span>
              <select
                value={config.sortDir}
                onChange={(event) =>
                  setConfig((cur) => ({
                    ...cur,
                    sortDir: event.currentTarget.value as TaskViewConfig["sortDir"],
                  }))
                }
              >
                <option value="desc">Descending</option>
                <option value="asc">Ascending</option>
              </select>
            </label>
          </div>

          <div className="task-view-field">
            <div className="task-view-field-header">
              <span>Task tables</span>
              {allSources.length > 0 && (
                <div className="task-view-segmented task-view-segmented-sm" role="group" aria-label="Task table scope">
                  <button
                    type="button"
                    data-active={sourceScope === "all" || undefined}
                    onClick={() => switchSourceScope("all")}
                  >
                    All ({allSources.length})
                  </button>
                  <button
                    type="button"
                    data-active={sourceScope === "selected" || undefined}
                    onClick={() => switchSourceScope("selected")}
                  >
                    Selected
                  </button>
                </div>
              )}
            </div>

            {allSources.length === 0 ? (
              <div className="task-view-sources-note">
                No task tables exist yet. Enable Tasks on any table from its settings.
              </div>
            ) : sourceScope === "all" ? (
              <div className="task-view-sources-note">
                {allSources.length === 1
                  ? "Includes all accessible task tables (1 available)."
                  : `Includes all ${allSources.length} accessible task tables.`}
              </div>
            ) : (
              <div className="task-view-checklist">
                {allSources.map((source) => (
                  <label key={source.id} className="task-view-check">
                    <input
                      type="checkbox"
                      checked={selectedSourceIds.includes(source.id)}
                      onChange={() => toggleSource(source.id)}
                    />
                    <AppIcon icon={appIcons.table} size={13} />
                    <span>{source.tableName}</span>
                  </label>
                ))}
              </div>
            )}
          </div>

          {error && <div className="task-view-editor-error" role="alert">{error}</div>}
        </div>

        <div className="task-view-editor-actions">
          {mode === "edit" && onDelete && (
            <button
              type="button"
              className="task-view-delete-btn"
              disabled={saving}
              onClick={() => void handleDelete()}
            >
              <AppIcon icon={appIcons.trash} size={14} />
              Delete
            </button>
          )}
          <span className="task-view-actions-spacer" />
          {mode === "edit" && onSaveAsNew && (
            <button type="button" disabled={saving} onClick={() => void handleSaveAsNew()}>
              Duplicate
            </button>
          )}
          <button type="button" disabled={saving} onClick={onClose}>Cancel</button>
          <button type="submit" className="task-view-primary-btn" disabled={saving}>
            {saving ? "Saving..." : mode === "create" ? "Create view" : "Save"}
          </button>
        </div>
      </form>
    </Modal>
  );
}
