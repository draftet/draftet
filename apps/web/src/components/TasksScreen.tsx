import React from "react";
import { colorAttributes } from "../colors.mjs";
import type { LocalSnapshot } from "db-js";
import { useAppStore } from "../appStore";
import { hasCapability } from "../authorization";
import { appIcons } from "../icons";
import { usePageOpening } from "../pageOpening";
import {
  taskService,
  type TaskItem,
  type TaskSource,
  type TaskView,
  type TaskViewConfig,
  type TasksResponse,
} from "../services";
import { AppIcon } from "./AppIcon";
import { PageLink } from "./PageLink";
import { nextToggleStatusOption } from "./TaskSubtasksSection";
import { countActiveFilters, TaskViewEditorModal } from "./TaskViewEditorModal";
import { Modal } from "./overlays";

const MAX_NESTING_DEPTH = 7;

type StatusGroup = "to_do" | "in_progress" | "complete";

const BOARD_COLUMNS: readonly { group: StatusGroup; label: string }[] = [
  { group: "to_do", label: "To do" },
  { group: "in_progress", label: "In progress" },
  { group: "complete", label: "Complete" },
];

type ExpandedBranch = {
  loading: boolean;
  items: TaskItem[];
};

export function TasksScreen({
  data,
  narrow = false,
  activeViewId = null,
  onSelectView,
  onOpenHome,
}: {
  data: LocalSnapshot;
  narrow?: boolean;
  activeViewId?: string | null;
  onSelectView?: (viewId: string | null) => void;
  onOpenHome?: () => void;
}) {
  const access = useAppStore((state) => state.authorization.access);
  const [response, setResponse] = React.useState<TasksResponse | null>(null);
  const [selectedViewId, setSelectedViewId] = React.useState<string | null>(activeViewId);
  const [search, setSearch] = React.useState("");
  const [query, setQuery] = React.useState("");
  const [mobileSearchOpen, setMobileSearchOpen] = React.useState(false);
  const [mobileSwitcherOpen, setMobileSwitcherOpen] = React.useState(false);
  const [loading, setLoading] = React.useState(true);
  const [loadingMore, setLoadingMore] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [viewEditor, setViewEditor] = React.useState<
    { mode: "create" } | { mode: "edit"; view: TaskView } | null
  >(null);
  const [expanded, setExpanded] = React.useState<Record<string, ExpandedBranch>>({});
  const [addingParentId, setAddingParentId] = React.useState<string | null>(null);
  const [draftTitle, setDraftTitle] = React.useState("");
  const [saving, setSaving] = React.useState(false);
  const [draggingTaskId, setDraggingTaskId] = React.useState<string | null>(null);
  const [draggingViewId, setDraggingViewId] = React.useState<string | null>(null);
  const [dropColumn, setDropColumn] = React.useState<StatusGroup | null>(null);
  const openPage = usePageOpening((state) => state.openPage);

  React.useEffect(() => {
    setSelectedViewId(activeViewId);
  }, [activeViewId]);

  const load = React.useCallback(async (cursor?: string | null, append = false, overrideViewId?: string | null) => {
    append ? setLoadingMore(true) : setLoading(true);
    setError(null);
    try {
      const targetViewId = overrideViewId !== undefined ? overrideViewId : selectedViewId;
      const next = await taskService.list(data.workspace.id, {
        viewId: targetViewId,
        search: query,
        cursor,
      });
      setResponse((current) => append && current ? { ...next, tasks: [...current.tasks, ...next.tasks] } : next);
      if (!append && !targetViewId && next.activeViewId) {
        setSelectedViewId(next.activeViewId);
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to load tasks");
    } finally {
      setLoading(false);
      setLoadingMore(false);
    }
  }, [data.workspace.id, selectedViewId, query]);

  const reloadExpanded = React.useCallback(async (ids: string[]) => {
    await Promise.all(
      ids.map(async (id) => {
        try {
          const res = await taskService.subtasks(data.workspace.id, id);
          setExpanded((cur) => (cur[id] ? { ...cur, [id]: { loading: false, items: res.subtasks } } : cur));
        } catch {
          // Ignore if parent disappeared or access changed
        }
      }),
    );
  }, [data.workspace.id]);

  React.useEffect(() => {
    setExpanded({});
    setAddingParentId(null);
    setDraftTitle("");
    void load();
  }, [load]);

  React.useEffect(() => {
    const timer = window.setTimeout(() => setQuery(search), 200);
    return () => window.clearTimeout(timer);
  }, [search]);

  React.useEffect(() => {
    function handleTableChanged() {
      void load();
    }
    window.addEventListener("table_changed", handleTableChanged);
    return () => window.removeEventListener("table_changed", handleTableChanged);
  }, [load]);

  const views = response?.views ?? [];
  const activeView = React.useMemo(
    () =>
      views.find((v) => v.id === (selectedViewId ?? response?.activeViewId)) ??
      views[0] ??
      null,
    [views, selectedViewId, response?.activeViewId],
  );

  const allAccessibleSources = React.useMemo(
    () => response?.sources ?? [],
    [response?.sources],
  );

  const sourcesById = React.useMemo(
    () => new Map(allAccessibleSources.map((source) => [source.id, source])),
    [allAccessibleSources],
  );

  const effectiveSubtaskMode = query.trim() ? "flat" : (activeView?.config.subtasks ?? "nested");
  const showParentBreadcrumb = effectiveSubtaskMode === "flat";
  const showNestedTree = effectiveSubtaskMode === "nested";
  const anySubtaskCapable = showNestedTree && allAccessibleSources.some((source) => Boolean(source.parentField));
  const activeFilterCount = activeView ? countActiveFilters(activeView.config) : 0;

  function selectView(viewId: string) {
    setSelectedViewId(viewId);
    setMobileSwitcherOpen(false);
    onSelectView?.(viewId);
  }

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

  async function toggleTaskStatus(task: TaskItem) {
    const source = sourcesById.get(task.taskSourceId);
    if (!source || !hasCapability(access.resources[source.tableId], "edit_content")) return;
    const targetOption = nextToggleStatusOption(source, task.status.group);
    if (!targetOption) return;
    setError(null);
    try {
      await taskService.setTaskStatus(data, source, task.id, targetOption.id);
      await load();
      await reloadExpanded(Object.keys(expanded));
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to update task status");
    }
  }

  async function moveTaskToStatusGroup(task: TaskItem, targetGroup: StatusGroup) {
    if (task.status.group === targetGroup) return;
    const source = sourcesById.get(task.taskSourceId);
    if (!source || !hasCapability(access.resources[source.tableId], "edit_content")) return;
    const targetOption = source.statusField.options.find((opt) => opt.group === targetGroup);
    if (!targetOption) return;
    setError(null);
    try {
      await taskService.setTaskStatus(data, source, task.id, targetOption.id);
      await load();
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to move task");
    }
  }

  async function createChildSubtask(parentTask: TaskItem, title: string) {
    const source = sourcesById.get(parentTask.taskSourceId);
    const trimmed = title.trim();
    if (!source?.parentField || !trimmed || saving) return;
    setSaving(true);
    setError(null);
    try {
      await taskService.createSubtask(data, source, parentTask.id, trimmed);
      setDraftTitle("");
      setAddingParentId(null);
      await load();
      const res = await taskService.subtasks(data.workspace.id, parentTask.id);
      setExpanded((cur) => ({ ...cur, [parentTask.id]: { loading: false, items: res.subtasks } }));
      await reloadExpanded(Object.keys(expanded).filter((id) => id !== parentTask.id));
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to create sub-task");
    } finally {
      setSaving(false);
    }
  }

  async function reorderViewsTo(fromId: string, toId: string) {
    if (fromId === toId) return;
    const fromIdx = views.findIndex((v) => v.id === fromId);
    const toIdx = views.findIndex((v) => v.id === toId);
    if (fromIdx < 0 || toIdx < 0) return;
    const reordered = [...views];
    const [moved] = reordered.splice(fromIdx, 1);
    reordered.splice(toIdx, 0, moved);
    try {
      const updated = await taskService.reorderViews(data.workspace.id, reordered.map((v) => v.id));
      setResponse((cur) => (cur ? { ...cur, views: updated } : cur));
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to reorder views");
    }
  }

  async function moveViewPosition(viewId: string, delta: -1 | 1) {
    const idx = views.findIndex((v) => v.id === viewId);
    const nextIdx = idx + delta;
    if (idx < 0 || nextIdx < 0 || nextIdx >= views.length) return;
    const reordered = [...views];
    const [moved] = reordered.splice(idx, 1);
    reordered.splice(nextIdx, 0, moved);
    const ids = reordered.map((v) => v.id);
    try {
      const updated = await taskService.reorderViews(data.workspace.id, ids);
      setResponse((cur) => (cur ? { ...cur, views: updated } : cur));
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to reorder views");
    }
  }

  const groupedList = React.useMemo(() => {
    const items = response?.tasks ?? [];
    const groupBy = activeView?.config.groupBy ?? "none";
    if (groupBy === "none") return [{ key: "all", label: null as string | null, items }];
    return groupTaskItems(items, groupBy, sourcesById);
  }, [response?.tasks, activeView?.config.groupBy, sourcesById]);

  const boardColumns = React.useMemo(() => {
    const allowed = activeView?.config.statusGroups ?? [];
    const visible = allowed.length > 0
      ? BOARD_COLUMNS.filter((col) => allowed.includes(col.group))
      : BOARD_COLUMNS;
    const items = response?.tasks ?? [];
    return visible.map((col) => ({
      ...col,
      items: items.filter((task) => task.status.group === col.group),
    }));
  }, [activeView?.config.statusGroups, response?.tasks]);

  return (
    <>
      {narrow && (
        <header className="content-topbar tasks-mobile-topbar">
          <div className="tasks-mobile-topbar-left">
            {onOpenHome && (
              <button className="home-button" type="button" aria-label="Home" onClick={onOpenHome}>
                <AppIcon icon={appIcons.hamburger} size={20} />
              </button>
            )}
            <button
              type="button"
              className="tasks-mobile-switcher"
              aria-haspopup="dialog"
              aria-expanded={mobileSwitcherOpen}
              onClick={() => setMobileSwitcherOpen(true)}
            >
              <AppIcon icon={activeView?.layout === "board" ? appIcons.columns : appIcons.checkboxList} size={16} />
              <span>{activeView ? activeView.name : "Tasks"}</span>
              <AppIcon icon={appIcons.chevronDown} size={15} />
            </button>
          </div>
          <div className="tasks-mobile-topbar-actions">
            <button
              type="button"
              className="tasks-mobile-icon-btn"
              data-active={mobileSearchOpen || Boolean(search) || undefined}
              aria-label="Search tasks"
              onClick={() => setMobileSearchOpen((open) => !open)}
            >
              <AppIcon icon={appIcons.search} size={18} />
            </button>
            {activeView && (
              <button
                type="button"
                className="tasks-mobile-icon-btn"
                data-active={activeFilterCount > 0 || undefined}
                aria-label="Edit view"
                onClick={() => setViewEditor({ mode: "edit", view: activeView })}
              >
                <AppIcon icon={appIcons.filter} size={18} />
                {activeFilterCount > 0 && <span className="tasks-filter-badge">{activeFilterCount}</span>}
              </button>
            )}
          </div>
        </header>
      )}

      <div className="tasks-screen" data-layout={activeView?.layout ?? "list"}>
        {narrow && mobileSearchOpen && (
          <div className="tasks-mobile-search-bar">
            <AppIcon icon={appIcons.search} size={15} />
            <input
              autoFocus
              aria-label="Search tasks"
              placeholder="Search tasks…"
              value={search}
              onChange={(event) => setSearch(event.currentTarget.value)}
            />
            {search && (
              <button type="button" aria-label="Clear search" onClick={() => setSearch("")}>
                <AppIcon icon={appIcons.close} size={14} />
              </button>
            )}
          </div>
        )}

        {!narrow && (
          <div className="tasks-toolbar">
            <div className="tasks-filters" role="tablist" aria-label="Task views">
              {views.map((view) => {
                const isActive = activeView?.id === view.id;
                return (
                  <button
                    key={view.id}
                    type="button"
                    role="tab"
                    draggable
                    aria-selected={isActive}
                    onClick={() => selectView(view.id)}
                    onDoubleClick={() => setViewEditor({ mode: "edit", view })}
                    onDragStart={(event) => {
                      setDraggingViewId(view.id);
                      event.dataTransfer.effectAllowed = "move";
                      event.dataTransfer.setData("text/plain", view.id);
                    }}
                    onDragOver={(event) => {
                      if (!draggingViewId || draggingViewId === view.id) return;
                      event.preventDefault();
                    }}
                    onDrop={(event) => {
                      event.preventDefault();
                      const fromId = event.dataTransfer.getData("text/plain") || draggingViewId;
                      setDraggingViewId(null);
                      if (fromId) void reorderViewsTo(fromId, view.id);
                    }}
                    onDragEnd={() => setDraggingViewId(null)}
                  >
                    {view.layout === "board" && <AppIcon icon={appIcons.columns} size={13} />}
                    <span className="tasks-tab-label" data-label={view.name}>{view.name}</span>
                  </button>
                );
              })}
              <button
                type="button"
                className="tasks-add-view-btn"
                title="New view"
                aria-label="New task view"
                onClick={() => setViewEditor({ mode: "create" })}
              >
                <AppIcon icon={appIcons.plus} size={14} />
              </button>
            </div>
            <div className="tasks-toolbar-actions">
              <label className="tasks-search">
                <AppIcon icon={appIcons.search} />
                <input
                  aria-label="Search tasks"
                  placeholder="Search"
                  value={search}
                  onChange={(event) => setSearch(event.currentTarget.value)}
                />
              </label>
              {activeView && (
                <button
                  className="tasks-view-button"
                  data-active={activeFilterCount > 0 || undefined}
                  type="button"
                  aria-haspopup="dialog"
                  onClick={() => setViewEditor({ mode: "edit", view: activeView })}
                >
                  <AppIcon icon={appIcons.filter} size={14} />
                  <span>View</span>
                  {activeFilterCount > 0 && <span className="tasks-filter-badge">{activeFilterCount}</span>}
                </button>
              )}
            </div>
          </div>
        )}

        {mobileSwitcherOpen && (
          <TaskViewsSheet
            views={views}
            activeViewId={activeView?.id ?? null}
            onClose={() => setMobileSwitcherOpen(false)}
            onSelect={selectView}
            onEdit={(view) => {
              setMobileSwitcherOpen(false);
              setViewEditor({ mode: "edit", view });
            }}
            onCreate={() => {
              setMobileSwitcherOpen(false);
              setViewEditor({ mode: "create" });
            }}
            onMove={moveViewPosition}
          />
        )}

        {viewEditor && (
          <TaskViewEditorModal
            mode={viewEditor.mode}
            initialView={viewEditor.mode === "edit" ? viewEditor.view : null}
            allSources={allAccessibleSources}
            members={response?.members ?? []}
            onClose={() => setViewEditor(null)}
            onSave={async (input) => {
              if (viewEditor.mode === "create") {
                const created = await taskService.createView(data.workspace.id, input);
                setSelectedViewId(created.id);
                onSelectView?.(created.id);
                await load(null, false, created.id);
              } else {
                await taskService.updateView(data.workspace.id, viewEditor.view.id, input);
                await load(null, false, viewEditor.view.id);
              }
            }}
            onSaveAsNew={
              viewEditor.mode === "edit"
                ? async (input) => {
                    const created = await taskService.createView(data.workspace.id, input);
                    setSelectedViewId(created.id);
                    onSelectView?.(created.id);
                    await load(null, false, created.id);
                  }
                : undefined
            }
            onDelete={
              viewEditor.mode === "edit"
                ? async () => {
                    const deletedId = viewEditor.view.id;
                    await taskService.deleteView(data.workspace.id, deletedId);
                    const remaining = views.filter((v) => v.id !== deletedId);
                    const fallbackId = remaining[0]?.id ?? null;
                    setSelectedViewId(fallbackId);
                    onSelectView?.(fallbackId);
                    await load(null, false, fallbackId);
                  }
                : undefined
            }
          />
        )}

        {error && <div className="error">{error}</div>}

        {loading && !response ? (
          <div className="tasks-state">Loading tasks...</div>
        ) : views.length === 0 ? (
          <div className="tasks-state">
            <strong>No task views</strong>
            <button type="button" onClick={() => setViewEditor({ mode: "create" })}>
              <AppIcon icon={appIcons.plus} size={14} /> Create view
            </button>
          </div>
        ) : allAccessibleSources.length === 0 ? (
          <div className="tasks-state">
            <strong>No task tables yet</strong>
            <span>Turn any table into a task table from its table settings.</span>
          </div>
        ) : activeView?.layout === "board" ? (
          <div className="tasks-board" aria-busy={loading}>
            {boardColumns.map((col) => (
              <section
                key={col.group}
                className="tasks-board-column"
                data-drop-active={dropColumn === col.group || undefined}
                onDragOver={(event) => {
                  if (!draggingTaskId) return;
                  event.preventDefault();
                  setDropColumn(col.group);
                }}
                onDragLeave={() => {
                  if (dropColumn === col.group) setDropColumn(null);
                }}
                onDrop={(event) => {
                  event.preventDefault();
                  const taskId = event.dataTransfer.getData("text/plain") || draggingTaskId;
                  setDropColumn(null);
                  setDraggingTaskId(null);
                  const task = (response?.tasks ?? []).find((item) => item.id === taskId);
                  if (task) void moveTaskToStatusGroup(task, col.group);
                }}
              >
                <header className="tasks-board-column-header">
                  <span className="task-completion" data-group={col.group} aria-hidden="true">
                    {col.group === "complete" && <AppIcon icon={appIcons.check} size={10} />}
                  </span>
                  <strong>{col.label}</strong>
                  <span className="tasks-board-count">{col.items.length}</span>
                </header>
                <div className="tasks-board-cards">
                  {col.items.map((task) => {
                    const source = sourcesById.get(task.taskSourceId);
                    const canEdit = source ? hasCapability(access.resources[source.tableId], "edit_content") : false;
                    const complete = task.status.group === "complete";
                    const dueDate = formatDueDate(task);
                    const totalSub = task.subtaskCount ?? 0;
                    const doneSub = task.completedSubtaskCount ?? 0;

                    return (
                      <article
                        key={task.id}
                        className="tasks-board-card"
                        data-complete={complete || undefined}
                        draggable={canEdit}
                        onDragStart={(event) => {
                          setDraggingTaskId(task.id);
                          event.dataTransfer.effectAllowed = "move";
                          event.dataTransfer.setData("text/plain", task.id);
                        }}
                        onDragEnd={() => {
                          setDraggingTaskId(null);
                          setDropColumn(null);
                        }}
                      >
                        {task.parentTitle && (
                          <div className="tasks-board-card-parent">{task.parentTitle}</div>
                        )}
                        <div className="tasks-board-card-top">
                          <button
                            type="button"
                            className="task-completion-button"
                            disabled={!canEdit}
                            aria-label={complete ? "Mark incomplete" : "Mark complete"}
                            onClick={() => void toggleTaskStatus(task)}
                          >
                            <span className="task-completion" data-group={task.status.group}>
                              {complete && <AppIcon icon={appIcons.check} size={10} />}
                            </span>
                          </button>
                          <PageLink
                            className="tasks-board-card-title"
                            pageId={task.id}
                            onNavigate={(pageId) => openPage(pageId, "side")}
                          >
                            {task.title || "Untitled"}
                          </PageLink>
                        </div>
                        <div className="tasks-board-card-meta">
                          <span className="task-status" {...colorAttributes(task.status.color)}>{task.status.name}</span>
                          {totalSub > 0 && (
                            <span
                              className="task-subtask-pill"
                              data-complete={doneSub === totalSub || undefined}
                            >
                              {doneSub}/{totalSub}
                            </span>
                          )}
                          {source && allAccessibleSources.length > 1 && (
                            <span className="task-source">
                              <AppIcon icon={appIcons.table} size={12} />
                              {source.tableName}
                            </span>
                          )}
                          {task.assignees.length > 0 && (
                            <span className="task-people">
                              <AppIcon icon={appIcons.user} size={12} />
                              {task.assignees.map((p) => p.name).join(", ")}
                            </span>
                          )}
                          {dueDate && (
                            <time className={isOverdue(task) ? "task-due is-overdue" : "task-due"}>
                              <AppIcon icon={appIcons.calendar} size={12} />
                              {dueDate}
                            </time>
                          )}
                        </div>
                      </article>
                    );
                  })}
                  {col.items.length === 0 && <div className="tasks-board-empty">No tasks</div>}
                </div>
              </section>
            ))}
          </div>
        ) : response?.tasks.length === 0 ? (
          <div className="tasks-state">No tasks match this view</div>
        ) : (
          <div className="task-list" aria-busy={loading}>
            {groupedList.map((group) => (
              <div key={group.key} className="task-group">
                {group.label && (
                  <div className="task-group-header">
                    <span>{group.label}</span>
                    <span className="task-group-count">{group.items.length}</span>
                  </div>
                )}
                {group.items.map((task) => (
                  <TaskTreeNode
                    key={task.id}
                    task={task}
                    depth={0}
                    sourcesById={sourcesById}
                    access={access}
                    showExpandColumn={anySubtaskCapable}
                    allowExpand={showNestedTree}
                    showParentBreadcrumb={showParentBreadcrumb}
                    expanded={expanded}
                    addingParentId={addingParentId}
                    draftTitle={draftTitle}
                    saving={saving}
                    onToggleExpand={toggleExpand}
                    onToggleStatus={toggleTaskStatus}
                    onOpen={(pageId) => openPage(pageId, "side")}
                    onStartAdd={(parentId) => {
                      setAddingParentId(parentId);
                      setDraftTitle("");
                    }}
                    onCancelAdd={() => {
                      setAddingParentId(null);
                      setDraftTitle("");
                    }}
                    onDraftChange={setDraftTitle}
                    onSubmitChild={createChildSubtask}
                  />
                ))}
              </div>
            ))}
            {response?.nextCursor && (
              <button
                className="tasks-load-more"
                type="button"
                disabled={loadingMore}
                onClick={() => void load(response.nextCursor, true)}
              >
                {loadingMore ? "Loading..." : "Load more"}
              </button>
            )}
          </div>
        )}
      </div>
    </>
  );
}

function TaskViewsSheet({
  views,
  activeViewId,
  onClose,
  onSelect,
  onEdit,
  onCreate,
  onMove,
}: {
  views: readonly TaskView[];
  activeViewId: string | null;
  onClose: () => void;
  onSelect: (viewId: string) => void;
  onEdit: (view: TaskView) => void;
  onCreate: () => void;
  onMove: (viewId: string, delta: -1 | 1) => Promise<void>;
}) {
  const [reordering, setReordering] = React.useState(false);

  return (
    <Modal
      backdropClassName="task-views-sheet-backdrop"
      className="task-views-sheet"
      aria-labelledby="task-views-sheet-title"
      onClose={onClose}
    >
      <div className="task-views-sheet-handle" aria-hidden="true" />
      <div className="task-views-sheet-header">
        <h2 id="task-views-sheet-title">Views</h2>
        <div className="task-views-sheet-header-actions">
          {views.length > 1 && (
            <button
              type="button"
              className="task-views-sheet-mode-btn"
              onClick={() => setReordering((v) => !v)}
            >
              {reordering ? "Done" : "Reorder"}
            </button>
          )}
          <button type="button" className="task-views-sheet-close" aria-label="Close" onClick={onClose}>
            <AppIcon icon={appIcons.close} size={16} />
          </button>
        </div>
      </div>

      <div className="task-views-sheet-list">
        {views.map((view, idx) => {
          const active = view.id === activeViewId;
          return (
            <div key={view.id} className="task-views-sheet-row" data-active={active || undefined}>
              <button
                type="button"
                className="task-views-sheet-select"
                onClick={() => onSelect(view.id)}
              >
                <AppIcon icon={view.layout === "board" ? appIcons.columns : appIcons.listBox} size={16} />
                <span className="task-views-sheet-name">{view.name}</span>
                {active && !reordering && <AppIcon icon={appIcons.check} size={16} />}
              </button>
              <div className="task-views-sheet-actions">
                {reordering ? (
                  <>
                    <button
                      type="button"
                      aria-label={`Move ${view.name} up`}
                      disabled={idx === 0}
                      onClick={() => void onMove(view.id, -1)}
                    >
                      <AppIcon icon={appIcons.arrowUp} size={15} />
                    </button>
                    <button
                      type="button"
                      aria-label={`Move ${view.name} down`}
                      disabled={idx === views.length - 1}
                      onClick={() => void onMove(view.id, 1)}
                    >
                      <AppIcon icon={appIcons.arrowDown} size={15} />
                    </button>
                  </>
                ) : (
                  <button
                    type="button"
                    aria-label={`Edit ${view.name}`}
                    onClick={() => onEdit(view)}
                  >
                    <AppIcon icon={appIcons.edit} size={15} />
                  </button>
                )}
              </div>
            </div>
          );
        })}
      </div>

      <div className="task-views-sheet-footer">
        <button type="button" className="task-views-sheet-create" onClick={onCreate}>
          <AppIcon icon={appIcons.plus} size={15} />
          New view
        </button>
      </div>
    </Modal>
  );
}

function TaskTreeNode({
  task,
  depth,
  sourcesById,
  access,
  showExpandColumn,
  allowExpand,
  showParentBreadcrumb,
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
  sourcesById: Map<string, TaskSource>;
  access: ReturnType<typeof useAppStore.getState>["authorization"]["access"];
  showExpandColumn: boolean;
  allowExpand: boolean;
  showParentBreadcrumb: boolean;
  expanded: Record<string, ExpandedBranch>;
  addingParentId: string | null;
  draftTitle: string;
  saving: boolean;
  onToggleExpand: (taskId: string) => void;
  onToggleStatus: (task: TaskItem) => void;
  onOpen: (pageId: string) => void;
  onStartAdd: (parentId: string) => void;
  onCancelAdd: () => void;
  onDraftChange: (value: string) => void;
  onSubmitChild: (parentTask: TaskItem, title: string) => Promise<void>;
}) {
  const source = sourcesById.get(task.taskSourceId);
  const sourceName = source?.tableName ?? "Table";
  const canEdit = source ? hasCapability(access.resources[source.tableId], "edit_content") : false;
  const canAddSubtask = allowExpand && Boolean(source?.parentField) && canEdit && depth < MAX_NESTING_DEPTH;
  const hasChildren = allowExpand && (task.directSubtaskCount ?? 0) > 0;
  const totalSubtasks = task.subtaskCount ?? 0;
  const completedSubtasks = task.completedSubtaskCount ?? 0;
  const branch = allowExpand ? expanded[task.id] : undefined;
  const isExpanded = Boolean(branch);
  const dueDate = formatDueDate(task);
  const hasAssignees = task.assignees.length > 0;
  const assignees = hasAssignees
    ? task.assignees.map((person) => person.name).join(", ")
    : "Unassigned";
  const complete = task.status.group === "complete";

  return (
    <div className="task-tree-branch">
      <div
        className="task-row"
        data-complete={complete}
        data-depth={depth}
        style={{ "--task-depth": depth } as React.CSSProperties}
      >
        {showExpandColumn && (
          hasChildren ? (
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
          )
        )}

        <button
          type="button"
          className="task-completion-button"
          disabled={!canEdit}
          aria-label={
            complete
              ? "Mark task incomplete"
              : task.status.group === "in_progress"
                ? "In progress — mark complete"
                : "Mark task complete"
          }
          onClick={() => onToggleStatus(task)}
        >
          <span className="task-completion" data-group={task.status.group}>
            {complete && <AppIcon icon={appIcons.check} size={10} />}
          </span>
        </button>

        <div className="task-row-main">
          <div className="task-row-primary">
            <PageLink className="task-title-link" pageId={task.id} onNavigate={onOpen}>
              {showParentBreadcrumb && depth === 0 && task.parentTitle && (
                <span className="task-parent-crumb">
                  {task.parentTitle}
                  <span aria-hidden="true"> › </span>
                </span>
              )}
              <span className="task-title">{task.title || "Untitled"}</span>
            </PageLink>

            {totalSubtasks > 0 && (
              <button
                type="button"
                className="task-subtask-pill"
                data-complete={completedSubtasks === totalSubtasks || undefined}
                title={`${completedSubtasks} of ${totalSubtasks} sub-tasks complete`}
                onClick={() => (allowExpand ? onToggleExpand(task.id) : onOpen(task.id))}
              >
                {completedSubtasks}/{totalSubtasks}
              </button>
            )}

            {canAddSubtask && (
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

          <div className="task-row-meta">
            <span className="task-status" {...colorAttributes(task.status.color)}>{task.status.name}</span>
            {depth === 0 && (
              <span className="task-source">
                <AppIcon icon={appIcons.table} size={14} />
                {sourceName}
              </span>
            )}
            <span className="task-people" data-unassigned={!hasAssignees || undefined}>
              <AppIcon icon={appIcons.user} size={14} />
              {assignees}
            </span>
            {dueDate ? (
              <time className={isOverdue(task) ? "task-due is-overdue" : "task-due"}>
                <AppIcon icon={appIcons.calendar} size={14} />
                {dueDate}
              </time>
            ) : (
              <span className="task-due task-due-empty" />
            )}
          </div>
        </div>
      </div>

      {isExpanded && branch && (
        <div className="task-tree-children">
          {branch.loading ? (
            <div className="task-tree-loading" style={{ paddingLeft: `${(depth + 1) * 22 + 30}px` }}>
              Loading sub-tasks…
            </div>
          ) : (
            branch.items.map((child) => (
              <TaskTreeNode
                key={child.id}
                task={child}
                depth={depth + 1}
                sourcesById={sourcesById}
                access={access}
                showExpandColumn={showExpandColumn}
                allowExpand={allowExpand}
                showParentBreadcrumb={false}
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
          style={{ paddingLeft: `${(depth + 1) * 22 + 28}px` }}
          onSubmit={(event) => {
            event.preventDefault();
            void onSubmitChild(task, draftTitle);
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

function groupTaskItems(
  items: readonly TaskItem[],
  groupBy: TaskViewConfig["groupBy"],
  sourcesById: Map<string, TaskSource>,
): Array<{ key: string; label: string; items: TaskItem[] }> {
  const buckets = new Map<string, { label: string; order: number; items: TaskItem[] }>();

  const add = (key: string, label: string, order: number, task: TaskItem) => {
    const existing = buckets.get(key);
    if (existing) existing.items.push(task);
    else buckets.set(key, { label, order, items: [task] });
  };

  const todayStart = Date.UTC(new Date().getUTCFullYear(), new Date().getUTCMonth(), new Date().getUTCDate());
  const tomorrowStart = todayStart + 86_400_000;
  const weekEnd = todayStart + 7 * 86_400_000;

  for (const task of items) {
    if (groupBy === "status_group") {
      if (task.status.group === "to_do") add("to_do", "To do", 0, task);
      else if (task.status.group === "in_progress") add("in_progress", "In progress", 1, task);
      else add("complete", "Complete", 2, task);
    } else if (groupBy === "source") {
      const name = sourcesById.get(task.taskSourceId)?.tableName ?? "Table";
      add(task.taskSourceId, name, 0, task);
    } else if (groupBy === "due_bucket") {
      if (typeof task.dueDate !== "number") {
        add("none", "No due date", 4, task);
      } else if (task.status.group !== "complete" && task.dueDate < Date.now()) {
        add("overdue", "Overdue", 0, task);
      } else if (task.dueDate >= todayStart && task.dueDate < tomorrowStart) {
        add("today", "Today", 1, task);
      } else if (task.dueDate >= tomorrowStart && task.dueDate < weekEnd) {
        add("upcoming", "Next 7 days", 2, task);
      } else {
        add("later", "Later", 3, task);
      }
    } else if (groupBy === "assignee") {
      if (task.assignees.length === 0) {
        add("unassigned", "Unassigned", 1, task);
      } else {
        const first = task.assignees[0];
        add(first.id, first.name, 0, task);
      }
    }
  }

  return Array.from(buckets.entries())
    .sort(([, a], [, b]) => a.order - b.order || a.label.localeCompare(b.label))
    .map(([key, bucket]) => ({ key, label: bucket.label, items: bucket.items }));
}

function formatDueDate(task: TaskItem): string {
  const value = task.dueDate;
  if (typeof value !== "number" || !Number.isFinite(value)) return "";
  const date = new Date(value);
  return new Intl.DateTimeFormat(undefined, {
    month: "short",
    day: "numeric",
    year: date.getUTCFullYear() === new Date().getUTCFullYear() ? undefined : "numeric",
    timeZone: "UTC",
  }).format(date);
}

function isOverdue(task: TaskItem): boolean {
  if (task.status.group === "complete") return false;
  return typeof task.dueDate === "number" ? task.dueDate < Date.now() : false;
}
