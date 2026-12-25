import React from "react";
import { colorAttributes } from "../colors.mjs";
import type { LocalSnapshot } from "db-js";
import { appIcons } from "../icons";
import { usePageOpening } from "../pageOpening";
import {
  taskService,
  type TaskItem,
  type TaskSource,
  type TaskSubtasksResponse,
} from "../services";
import { AppIcon } from "./AppIcon";
import { PageLink } from "./PageLink";

const MAX_NESTING_DEPTH = 7;

export function TaskSubtasksSection({
  data,
  rowId,
  taskSource,
  canEdit,
  onChanged,
}: {
  data: LocalSnapshot;
  rowId: string;
  taskSource: TaskSource;
  canEdit: boolean;
  onChanged?: () => void;
}) {
  const openPage = usePageOpening((state) => state.openPage);
  const [payload, setPayload] = React.useState<TaskSubtasksResponse | null>(null);
  const [expanded, setExpanded] = React.useState<Record<string, { loading: boolean; items: TaskItem[] }>>({});
  const [addingParentId, setAddingParentId] = React.useState<string | null>(null);
  const [draftTitle, setDraftTitle] = React.useState("");
  const [newRootTitle, setNewRootTitle] = React.useState("");
  const [saving, setSaving] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  const loadRoot = React.useCallback(async () => {
    try {
      setError(null);
      const next = await taskService.subtasks(data.workspace.id, rowId);
      setPayload(next);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to load sub-tasks");
    }
  }, [data.workspace.id, rowId]);

  React.useEffect(() => {
    setExpanded({});
    setAddingParentId(null);
    setDraftTitle("");
    setNewRootTitle("");
    void loadRoot();
  }, [loadRoot]);

  React.useEffect(() => {
    function handleTableChanged(event: Event) {
      const detail = (event as CustomEvent<{ tableId?: string }>).detail;
      if (detail?.tableId === taskSource.tableId) {
        void loadRoot();
      }
    }
    window.addEventListener("table_changed", handleTableChanged);
    return () => window.removeEventListener("table_changed", handleTableChanged);
  }, [loadRoot, taskSource.tableId]);

  const reloadExpanded = React.useCallback(async (ids: string[]) => {
    await Promise.all(
      ids.map(async (id) => {
        try {
          const res = await taskService.subtasks(data.workspace.id, id);
          setExpanded((cur) => (cur[id] ? { ...cur, [id]: { loading: false, items: res.subtasks } } : cur));
        } catch {
          // Keep current state if an expanded child was deleted or became inaccessible
        }
      }),
    );
  }, [data.workspace.id]);

  async function toggleExpand(taskId: string) {
    if (expanded[taskId]) {
      setExpanded((cur) => {
        const next = { ...cur };
        delete next[taskId];
        return next;
      });
      return;
    }
    setExpanded((cur) => ({ ...cur, [taskId]: { loading: true, items: [] } }));
    try {
      const res = await taskService.subtasks(data.workspace.id, taskId);
      setExpanded((cur) => ({ ...cur, [taskId]: { loading: false, items: res.subtasks } }));
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to load sub-tasks");
      setExpanded((cur) => {
        const next = { ...cur };
        delete next[taskId];
        return next;
      });
    }
  }

  async function toggleStatus(task: TaskItem) {
    const source = payload?.taskSource ?? taskSource;
    const targetOption = nextToggleStatusOption(source, task.status.group);
    if (!targetOption || !canEdit) return;
    setError(null);
    try {
      await taskService.setTaskStatus(data, source, task.id, targetOption.id);
      window.dispatchEvent(new CustomEvent("table_changed", { detail: { tableId: source.tableId } }));
      await loadRoot();
      await reloadExpanded(Object.keys(expanded));
      onChanged?.();
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to update status");
    }
  }

  async function createChild(parentId: string, title: string) {
    const trimmed = title.trim();
    const source = payload?.taskSource ?? taskSource;
    if (!trimmed || !canEdit || saving) return;
    setSaving(true);
    setError(null);
    try {
      await taskService.createSubtask(data, source, parentId, trimmed);
      window.dispatchEvent(new CustomEvent("table_changed", { detail: { tableId: source.tableId } }));
      await loadRoot();
      if (parentId !== rowId) {
        const res = await taskService.subtasks(data.workspace.id, parentId);
        setExpanded((cur) => ({ ...cur, [parentId]: { loading: false, items: res.subtasks } }));
      }
      await reloadExpanded(Object.keys(expanded).filter((id) => id !== parentId));
      if (parentId === rowId) {
        setNewRootTitle("");
      } else {
        setDraftTitle("");
        setAddingParentId(null);
      }
      onChanged?.();
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to create sub-task");
    } finally {
      setSaving(false);
    }
  }

  if (!taskSource.parentField) return null;

  const ancestors = payload?.ancestors ?? [];
  const subtasks = payload?.subtasks ?? [];
  const progress = payload?.progress ?? { total: 0, completed: 0 };
  const pct = progress.total > 0 ? Math.round((progress.completed / progress.total) * 100) : 0;

  return (
    <div className="task-subtasks-section">
      {ancestors.length > 0 && (
        <nav className="task-ancestors" aria-label="Parent tasks">
          {ancestors.map((ancestor, idx) => (
            <React.Fragment key={ancestor.id}>
              {idx > 0 && <span className="task-ancestor-sep" aria-hidden="true">/</span>}
              <PageLink
                className="task-ancestor-link"
                pageId={ancestor.id}
                onNavigate={(id) => openPage(id, "side")}
              >
                {ancestor.title || "Untitled"}
              </PageLink>
            </React.Fragment>
          ))}
        </nav>
      )}

      <div className="task-subtasks-header">
        <span className="task-subtasks-heading">
          Sub-tasks
          {progress.total > 0 && (
            <span className="task-subtasks-count" data-complete={progress.completed === progress.total || undefined}>
              {progress.completed}/{progress.total}
            </span>
          )}
        </span>
        {progress.total > 0 && (
          <span className="task-progress-bar" aria-label={`${progress.completed} of ${progress.total} complete`}>
            <span className="task-progress-fill" style={{ width: `${pct}%` }} />
          </span>
        )}
      </div>

      {subtasks.length > 0 && (
        <div className="task-subtasks-list">
          {subtasks.map((child) => (
            <SubtaskTreeNode
              key={child.id}
              task={child}
              depth={0}
              canEdit={canEdit}
              expanded={expanded}
              addingParentId={addingParentId}
              draftTitle={draftTitle}
              saving={saving}
              onToggleExpand={toggleExpand}
              onToggleStatus={toggleStatus}
              onOpen={(id) => openPage(id, "side")}
              onStartAdd={(parentId) => {
                setAddingParentId(parentId);
                setDraftTitle("");
              }}
              onCancelAdd={() => {
                setAddingParentId(null);
                setDraftTitle("");
              }}
              onDraftChange={setDraftTitle}
              onSubmitChild={createChild}
            />
          ))}
        </div>
      )}

      {canEdit && (
        <form
          className="task-subtask-composer"
          onSubmit={(event) => {
            event.preventDefault();
            void createChild(rowId, newRootTitle);
          }}
        >
          <AppIcon icon={appIcons.plus} size={13} />
          <input
            type="text"
            value={newRootTitle}
            disabled={saving}
            placeholder="Add a sub-task…"
            aria-label="Add a sub-task"
            onChange={(event) => setNewRootTitle(event.currentTarget.value)}
          />
          {newRootTitle.trim() && (
            <button type="submit" disabled={saving}>Add</button>
          )}
        </form>
      )}

      {error && <div className="row-properties-error" role="alert">{error}</div>}
    </div>
  );
}

function SubtaskTreeNode({
  task,
  depth,
  canEdit,
  expanded,
  addingParentId,
  draftTitle,
  saving,
  onToggleExpand,
  onToggleStatus,
  onOpen,
  onStartAdd,
  onCancelAdd,
  onDraftChange,
  onSubmitChild,
}: {
  task: TaskItem;
  depth: number;
  canEdit: boolean;
  expanded: Record<string, { loading: boolean; items: TaskItem[] }>;
  addingParentId: string | null;
  draftTitle: string;
  saving: boolean;
  onToggleExpand: (taskId: string) => void;
  onToggleStatus: (task: TaskItem) => void;
  onOpen: (pageId: string) => void;
  onStartAdd: (parentId: string) => void;
  onCancelAdd: () => void;
  onDraftChange: (value: string) => void;
  onSubmitChild: (parentId: string, title: string) => Promise<void>;
}) {
  const complete = task.status.group === "complete";
  const hasChildren = (task.directSubtaskCount ?? 0) > 0;
  const totalSubtasks = task.subtaskCount ?? 0;
  const completedSubtasks = task.completedSubtaskCount ?? 0;
  const branch = expanded[task.id];
  const isExpanded = Boolean(branch);
  const canNestFurther = canEdit && depth < MAX_NESTING_DEPTH;

  return (
    <div className="task-tree-branch">
      <div
        className="task-subtask-row"
        data-complete={complete}
        style={{ paddingLeft: `${depth * 20 + 6}px` }}
      >
        {hasChildren ? (
          <button
            type="button"
            className="task-expand-button"
            aria-label={isExpanded ? "Collapse sub-tasks" : "Expand sub-tasks"}
            aria-expanded={isExpanded}
            onClick={() => onToggleExpand(task.id)}
          >
            <AppIcon icon={isExpanded ? appIcons.chevronDown : appIcons.chevronRight} size={13} />
          </button>
        ) : (
          <span className="task-expand-spacer" aria-hidden="true" />
        )}

        <button
          type="button"
          className="task-completion-button"
          disabled={!canEdit}
          aria-label={complete ? "Mark incomplete" : "Mark complete"}
          onClick={() => onToggleStatus(task)}
        >
          <span className="task-completion" data-group={task.status.group}>
            {complete && <AppIcon icon={appIcons.check} size={10} />}
          </span>
        </button>

        <PageLink className="task-subtask-title" pageId={task.id} onNavigate={onOpen}>
          {task.title || "Untitled"}
        </PageLink>

        {totalSubtasks > 0 && (
          <span
            className="task-subtask-pill"
            data-complete={completedSubtasks === totalSubtasks || undefined}
            title={`${completedSubtasks} of ${totalSubtasks} sub-tasks complete`}
          >
            {completedSubtasks}/{totalSubtasks}
          </span>
        )}

        <span className="task-status" {...colorAttributes(task.status.color)}>{task.status.name}</span>

        {canNestFurther && (
          <button
            type="button"
            className="task-add-subtask-trigger"
            title="Add sub-task"
            aria-label={`Add sub-task under ${task.title || "Untitled"}`}
            onClick={() => onStartAdd(task.id)}
          >
            <AppIcon icon={appIcons.plus} size={13} />
          </button>
        )}
      </div>

      {isExpanded && (
        <div className="task-tree-children">
          {branch.loading ? (
            <div className="task-tree-loading" style={{ paddingLeft: `${(depth + 1) * 20 + 26}px` }}>
              Loading sub-tasks…
            </div>
          ) : (
            branch.items.map((grandchild) => (
              <SubtaskTreeNode
                key={grandchild.id}
                task={grandchild}
                depth={depth + 1}
                canEdit={canEdit}
                expanded={expanded}
                addingParentId={addingParentId}
                draftTitle={draftTitle}
                saving={saving}
                onToggleExpand={onToggleExpand}
                onToggleStatus={onToggleStatus}
                onOpen={onOpen}
                onStartAdd={onStartAdd}
                onCancelAdd={onCancelAdd}
                onDraftChange={onDraftChange}
                onSubmitChild={onSubmitChild}
              />
            ))
          )}
        </div>
      )}

      {addingParentId === task.id && (
        <form
          className="task-subtask-inline-add"
          style={{ paddingLeft: `${(depth + 1) * 20 + 24}px` }}
          onSubmit={(event) => {
            event.preventDefault();
            void onSubmitChild(task.id, draftTitle);
          }}
        >
          <input
            autoFocus
            type="text"
            value={draftTitle}
            disabled={saving}
            placeholder="Sub-task title…"
            aria-label="Sub-task title"
            onChange={(event) => onDraftChange(event.currentTarget.value)}
            onKeyDown={(event) => {
              if (event.key === "Escape") onCancelAdd();
            }}
          />
          <button type="submit" disabled={saving || !draftTitle.trim()}>Add</button>
          <button type="button" disabled={saving} onClick={onCancelAdd}>Cancel</button>
        </form>
      )}
    </div>
  );
}

export function nextToggleStatusOption(source: TaskSource, currentGroup: string) {
  const options = source.statusField.options;
  if (currentGroup === "complete") {
    return options.find((opt) => opt.group === "to_do") ?? options.find((opt) => opt.group !== "complete") ?? null;
  }
  return options.find((opt) => opt.group === "complete") ?? null;
}
