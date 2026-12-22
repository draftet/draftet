import React from "react";
import { useAppStore } from "../appStore";
import { appIcons } from "../icons";
import {
  errorMessage,
  notificationService,
  type NotificationItem,
  type NotificationKind,
  type NotificationTab,
} from "../services";
import { AppIcon } from "./AppIcon";

const TABS: Array<{ id: NotificationTab; label: string }> = [
  { id: "inbox", label: "Inbox" },
  { id: "unread", label: "Unread" },
  { id: "snoozed", label: "Snoozed" },
  { id: "archived", label: "Archived" },
];

const KIND_FILTERS: Array<{ id: NotificationKind | ""; label: string }> = [
  { id: "", label: "All types" },
  { id: "message_mention", label: "Mentions" },
  { id: "thread_reply", label: "Replies" },
  { id: "page_mention", label: "Page mentions" },
  { id: "task_assigned", label: "Assigned tasks" },
  { id: "date_reminder", label: "Reminders" },
  { id: "resource_shared", label: "Shared with you" },
  { id: "agent_session", label: "Agent updates" },
  { id: "offline_conflict", label: "Offline conflicts" },
];

function kindMeta(kind: NotificationKind): { label: string; icon: (typeof appIcons)[keyof typeof appIcons] } {
  switch (kind) {
    case "message_mention":
      return { label: "Mention", icon: appIcons.conversation };
    case "thread_reply":
      return { label: "Reply", icon: appIcons.quote };
    case "page_mention":
      return { label: "Page mention", icon: appIcons.page };
    case "task_assigned":
      return { label: "Assigned", icon: appIcons.checkboxList };
    case "date_reminder":
      return { label: "Reminder", icon: appIcons.bell };
    case "offline_conflict":
      return { label: "Conflict", icon: appIcons.gitBranch };
    case "resource_shared":
      return { label: "Shared", icon: appIcons.userAdd };
    case "agent_session":
      return { label: "Agent", icon: appIcons.robot };
  }
}

function formatRelativeTime(iso: string | null): string {
  if (!iso) return "";
  const ts = Date.parse(iso);
  if (Number.isNaN(ts)) return "";
  const diffSec = Math.round((Date.now() - ts) / 1000);
  if (diffSec < 45) return "Now";
  const diffMin = Math.round(diffSec / 60);
  if (diffMin < 60) return `${diffMin}m`;
  const diffHr = Math.round(diffMin / 60);
  if (diffHr < 24) return `${diffHr}h`;
  const diffDays = Math.round(diffHr / 24);
  if (diffDays < 7) return `${diffDays}d`;
  return new Date(ts).toLocaleDateString(undefined, { month: "short", day: "numeric" });
}

function computeSnoozeUntil(preset: "1h" | "tomorrow" | "next_week"): string {
  const now = new Date();
  if (preset === "1h") {
    return new Date(now.getTime() + 60 * 60 * 1000).toISOString();
  }
  const target = new Date(now);
  if (preset === "tomorrow") {
    target.setDate(target.getDate() + 1);
    target.setHours(9, 0, 0, 0);
    return target.toISOString();
  }
  const daysUntilMon = ((8 - target.getDay()) % 7) || 7;
  target.setDate(target.getDate() + daysUntilMon);
  target.setHours(9, 0, 0, 0);
  return target.toISOString();
}

export function InboxScreen({
  narrow,
  onOpenHome,
  onNavigateTarget,
  onOpenNotificationSettings,
}: {
  narrow: boolean;
  onOpenHome?: () => void;
  onNavigateTarget: (targetUrl: string, item: NotificationItem) => void;
  onOpenNotificationSettings: () => void;
}) {
  const unreadCount = useAppStore((s) => s.attention.unreadNotificationsCount);
  const version = useAppStore((s) => s.attention.notificationsVersion);

  const [tab, setTab] = React.useState<NotificationTab>("inbox");
  const [kindFilter, setKindFilter] = React.useState<NotificationKind | null>(null);
  const [items, setItems] = React.useState<readonly NotificationItem[] | null>(null);
  const [error, setError] = React.useState<string | null>(null);
  const [busyId, setBusyId] = React.useState<string | null>(null);
  const [markingAll, setMarkingAll] = React.useState(false);
  const [snoozeMenuId, setSnoozeMenuId] = React.useState<string | null>(null);

  const load = React.useCallback(async () => {
    setError(null);
    try {
      const res = await notificationService.list({ tab, kind: kindFilter, limit: 80 });
      setItems(res.notifications);
      useAppStore.getState().setUnreadNotificationsCount(res.unreadCount);
    } catch (err) {
      setError(errorMessage(err));
    }
  }, [tab, kindFilter]);

  React.useEffect(() => {
    void load();
  }, [load, version]);

  React.useEffect(() => {
    if (!snoozeMenuId) return;
    const onPointerDown = (event: PointerEvent) => {
      const target = event.target as HTMLElement | null;
      if (target?.closest("[data-snooze-menu]")) return;
      setSnoozeMenuId(null);
    };
    window.addEventListener("pointerdown", onPointerDown);
    return () => window.removeEventListener("pointerdown", onPointerDown);
  }, [snoozeMenuId]);

  async function handleOpen(item: NotificationItem) {
    if (!item.readAt) {
      try {
        const res = await notificationService.markRead(item.id);
        useAppStore.getState().setUnreadNotificationsCount(res.unreadCount);
        setItems((prev) =>
          prev
            ? prev.map((candidate) => (candidate.id === item.id ? res.notification : candidate))
            : prev,
        );
      } catch {
        // Navigate even if marking read fails transiently.
      }
    }
    onNavigateTarget(item.targetUrl, item);
  }

  async function handleToggleRead(item: NotificationItem, event: React.MouseEvent) {
    event.stopPropagation();
    setBusyId(item.id);
    try {
      const res = item.readAt
        ? await notificationService.markUnread(item.id)
        : await notificationService.markRead(item.id);
      useAppStore.getState().setUnreadNotificationsCount(res.unreadCount);
      await load();
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusyId(null);
    }
  }

  async function handleArchive(item: NotificationItem, event: React.MouseEvent) {
    event.stopPropagation();
    setBusyId(item.id);
    try {
      const res = item.archivedAt
        ? await notificationService.unarchive(item.id)
        : await notificationService.archive(item.id);
      useAppStore.getState().setUnreadNotificationsCount(res.unreadCount);
      await load();
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusyId(null);
    }
  }

  async function handleSnooze(item: NotificationItem, preset: "1h" | "tomorrow" | "next_week") {
    setSnoozeMenuId(null);
    setBusyId(item.id);
    try {
      const res = await notificationService.snooze(item.id, computeSnoozeUntil(preset));
      useAppStore.getState().setUnreadNotificationsCount(res.unreadCount);
      await load();
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusyId(null);
    }
  }

  async function handleMarkAllRead() {
    setMarkingAll(true);
    try {
      const res = await notificationService.markAllRead();
      useAppStore.getState().setUnreadNotificationsCount(res.unreadCount);
      await load();
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setMarkingAll(false);
    }
  }

  const activeKindLabel = KIND_FILTERS.find((f) => f.id === (kindFilter ?? ""))?.label ?? "All types";

  return (
    <div className="inbox-screen">
      <div className="tasks-toolbar inbox-toolbar-bar">
        <div className="inbox-toolbar-left">
          {narrow && onOpenHome && (
            <button type="button" className="tasks-view-button" aria-label="Open sidebar" onClick={onOpenHome}>
              <AppIcon icon={appIcons.hamburger} size={16} />
            </button>
          )}
          <div className="tasks-filters" role="tablist" aria-label="Inbox views">
            {TABS.map((entry) => (
              <button
                key={entry.id}
                type="button"
                role="tab"
                aria-selected={tab === entry.id}
                onClick={() => setTab(entry.id)}
              >
                <span className="tasks-tab-label" data-label={entry.label}>
                  {entry.label}
                </span>
                {entry.id === "unread" && unreadCount > 0 ? (
                  <span className="tasks-filter-badge">{unreadCount > 99 ? "99+" : unreadCount}</span>
                ) : null}
              </button>
            ))}
          </div>
        </div>

        <div className="tasks-toolbar-actions">
          <label className="tasks-view-button inbox-filter-select" data-active={kindFilter !== null ? "true" : undefined}>
            <AppIcon icon={appIcons.filter} size={14} />
            <span>{activeKindLabel}</span>
            <select
              aria-label="Filter by notification type"
              value={kindFilter ?? ""}
              onChange={(event) => {
                const val = event.currentTarget.value;
                setKindFilter(val ? (val as NotificationKind) : null);
              }}
            >
              {KIND_FILTERS.map((entry) => (
                <option key={entry.id || "all"} value={entry.id}>
                  {entry.label}
                </option>
              ))}
            </select>
          </label>

          {unreadCount > 0 && (
            <button
              type="button"
              className="tasks-view-button"
              disabled={markingAll}
              onClick={() => void handleMarkAllRead()}
            >
              <AppIcon icon={appIcons.check} size={14} />
              <span>{markingAll ? "Marking…" : "Mark all read"}</span>
            </button>
          )}

          <button
            type="button"
            className="tasks-view-button"
            onClick={onOpenNotificationSettings}
            title="Notification & push settings"
          >
            <AppIcon icon={appIcons.settings} size={14} />
            <span>Settings</span>
          </button>
        </div>
      </div>

      {error && (
        <div className="inbox-error" role="alert">
          {error}
        </div>
      )}

      {items === null ? (
        <div className="inbox-empty">Loading notifications…</div>
      ) : items.length === 0 ? (
        <div className="inbox-empty">
          <AppIcon icon={appIcons.inbox} size={24} />
          <strong>
            {tab === "unread"
              ? "All caught up"
              : tab === "snoozed"
                ? "No snoozed notifications"
                : tab === "archived"
                  ? "No archived notifications"
                  : "No notifications yet"}
          </strong>
          <p>Mentions, thread replies, assigned tasks, reminders, shares, and agent updates appear here.</p>
        </div>
      ) : (
        <div className="inbox-list" role="list">
          {items.map((item) => {
            const meta = kindMeta(item.kind);
            const isUnread = !item.readAt;
            const isBusy = busyId === item.id;
            return (
              <div
                key={item.id}
                role="listitem"
                className="inbox-row"
                data-unread={isUnread || undefined}
                data-busy={isBusy || undefined}
              >
                <button
                  type="button"
                  className="inbox-row-main"
                  onClick={() => void handleOpen(item)}
                >
                  <span className="inbox-row-dot" aria-hidden="true" />
                  <span className="inbox-row-icon" title={meta.label}>
                    <AppIcon icon={meta.icon} size={15} />
                  </span>
                  <span className="inbox-row-body-wrap">
                    <span className="inbox-row-line">
                      <span className="inbox-row-title">{item.title}</span>
                      <span className="inbox-row-kind">{meta.label}</span>
                    </span>
                    {item.body && <span className="inbox-row-snippet">{item.body}</span>}
                    {item.snoozedUntil && (
                      <span className="inbox-row-snooze">
                        <AppIcon icon={appIcons.clock} size={12} />
                        Snoozed until {new Date(item.snoozedUntil).toLocaleString()}
                      </span>
                    )}
                  </span>
                  <span className="inbox-row-time" title={item.insertedAt ?? undefined}>
                    {formatRelativeTime(item.insertedAt)}
                  </span>
                </button>

                <div className="inbox-row-actions" data-snooze-menu={snoozeMenuId === item.id ? "true" : undefined}>
                  <button
                    type="button"
                    className="inbox-icon-btn"
                    disabled={isBusy}
                    title={isUnread ? "Mark as read" : "Mark as unread"}
                    aria-label={isUnread ? "Mark as read" : "Mark as unread"}
                    onClick={(event) => void handleToggleRead(item, event)}
                  >
                    <AppIcon icon={appIcons.check} size={14} />
                  </button>

                  {!item.archivedAt && (
                    <div className="inbox-snooze-wrap" data-snooze-menu="true">
                      <button
                        type="button"
                        className="inbox-icon-btn"
                        disabled={isBusy}
                        title="Snooze"
                        aria-label="Snooze notification"
                        onClick={(event) => {
                          event.stopPropagation();
                          setSnoozeMenuId((cur) => (cur === item.id ? null : item.id));
                        }}
                      >
                        <AppIcon icon={appIcons.clock} size={14} />
                      </button>
                      {snoozeMenuId === item.id && (
                        <div className="inbox-snooze-menu" role="menu">
                          <button type="button" role="menuitem" onClick={() => void handleSnooze(item, "1h")}>
                            In 1 hour
                          </button>
                          <button type="button" role="menuitem" onClick={() => void handleSnooze(item, "tomorrow")}>
                            Tomorrow 9:00 AM
                          </button>
                          <button type="button" role="menuitem" onClick={() => void handleSnooze(item, "next_week")}>
                            Next Monday 9:00 AM
                          </button>
                        </div>
                      )}
                    </div>
                  )}

                  <button
                    type="button"
                    className="inbox-icon-btn"
                    disabled={isBusy}
                    title={item.archivedAt ? "Move back to Inbox" : "Archive"}
                    aria-label={item.archivedAt ? "Unarchive notification" : "Archive notification"}
                    onClick={(event) => void handleArchive(item, event)}
                  >
                    <AppIcon icon={appIcons.archive} size={14} />
                  </button>
                </div>
              </div>
            );
          })}
        </div>
      )}
    </div>
  );
}
