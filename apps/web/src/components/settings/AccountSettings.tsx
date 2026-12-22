import React from "react";
import { useAppStore } from "../../appStore";
import {
  getActiveWebPushSubscription,
  getWebPushPermission,
  isWebPushSupported,
  subscribeWebPush,
  unsubscribeWebPush,
} from "../../client/WebPush";
import {
  authService,
  notificationService,
  tableService,
  type ActiveSession,
  type CliToken,
  type NotificationKind,
  type NotificationPreferences,
  type PushSubscriptionItem,
} from "../../services";
import { ThemePicker } from "../ThemePicker";
import {
  describeUserAgent,
  formatSessionTime,
  sessionMethodLabel,
  SettingsPageHeader,
} from "./shared";

export function AppearanceSettings({ workspaceId }: { workspaceId: string }) {
  return (
    <div className="settings-page">
      <SettingsPageHeader
        title="Appearance"
        description="Customize your personal theme. Your selection overrides the workspace default only for you."
      />
      <section className="settings-detail-section">
        <h4>Theme</h4>
        <p>Choose a preset or configure a custom background, accent color, and contrast.</p>
        <ThemePicker scope="user" workspaceId={workspaceId} />
      </section>
    </div>
  );
}

const NOTIFICATION_KIND_ROWS: Array<{ kind: NotificationKind; label: string; description: string }> = [
  { kind: "message_mention", label: "Message mentions", description: "When someone @mentions you in a channel or thread" },
  { kind: "thread_reply", label: "Thread replies", description: "Replies to threads you started or participated in" },
  { kind: "page_mention", label: "Page mentions", description: "When someone @mentions you inside a page" },
  { kind: "task_assigned", label: "Task assignments", description: "When you are assigned to a table row or task" },
  { kind: "date_reminder", label: "Date reminders", description: "Scheduled reminders on table date fields" },
  { kind: "resource_shared", label: "Shared with you", description: "When someone grants you access to a page or resource" },
  { kind: "agent_session", label: "Agent updates", description: "When an agent finishes, fails, or needs approval" },
  { kind: "offline_conflict", label: "Offline conflicts", description: "When offline edits create a conflict branch or recovery page" },
];

export function NotificationsSettings({ workspaceId }: { workspaceId: string }) {
  const deviceId = useAppStore((s) => s.auth.deviceId);
  const [prefs, setPrefs] = React.useState<NotificationPreferences | null>(null);
  const [subs, setSubs] = React.useState<readonly PushSubscriptionItem[] | null>(null);
  const [saving, setSaving] = React.useState(false);
  const [pushBusy, setPushBusy] = React.useState(false);
  const [removingId, setRemovingId] = React.useState<string | null>(null);
  const [error, setError] = React.useState<string | null>(null);
  const [notice, setNotice] = React.useState<string | null>(null);
  const [browserSubscribed, setBrowserSubscribed] = React.useState(false);

  const webPushSupported = isWebPushSupported();
  const browserPermission = getWebPushPermission();

  const load = React.useCallback(async () => {
    setError(null);
    try {
      const [loadedPrefs, loadedSubs, activeSub] = await Promise.all([
        notificationService.getPreferences(),
        notificationService.listSubscriptions(),
        getActiveWebPushSubscription(),
      ]);
      setPrefs(loadedPrefs);
      setSubs(loadedSubs);
      setBrowserSubscribed(
        Boolean(activeSub) && loadedSubs.some((s) => s.deviceId === deviceId && s.platform === "web"),
      );
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Could not load notification preferences");
    }
  }, [deviceId]);

  React.useEffect(() => {
    void load();
  }, [load, workspaceId]);

  async function savePrefs(patch: Partial<NotificationPreferences>) {
    if (!prefs) return;
    setSaving(true);
    setError(null);
    try {
      const updated = await notificationService.updatePreferences(patch);
      setPrefs(updated);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Could not save notification preferences");
    } finally {
      setSaving(false);
    }
  }

  async function toggleBrowserPush() {
    setPushBusy(true);
    setError(null);
    setNotice(null);
    try {
      if (browserSubscribed) {
        const currentSub = subs?.find((s) => s.deviceId === deviceId && s.platform === "web");
        await unsubscribeWebPush(currentSub?.id);
        setNotice("Push notifications disabled on this browser.");
      } else {
        await subscribeWebPush();
        setNotice("Push notifications enabled on this browser.");
      }
      await load();
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Could not update push notifications");
    } finally {
      setPushBusy(false);
    }
  }

  async function removeSubscription(id: string) {
    setRemovingId(id);
    setError(null);
    try {
      await notificationService.deleteSubscription(id);
      await load();
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Could not remove device");
    } finally {
      setRemovingId(null);
    }
  }

  function toggleKindChannel(kind: NotificationKind, channel: "inbox" | "push", value: boolean) {
    if (!prefs) return;
    const current = prefs.channels[kind] ?? { inbox: true, push: true };
    void savePrefs({
      channels: {
        ...prefs.channels,
        [kind]: { ...current, [channel]: value },
      },
    });
  }

  return (
    <div className="settings-page">
      <SettingsPageHeader
        title="Notifications"
        description="Choose how inbox alerts, push notifications, and quiet hours work for you."
        actions={
          webPushSupported ? (
            <button
              type="button"
              className={browserSubscribed ? undefined : "primary"}
              disabled={pushBusy}
              onClick={() => void toggleBrowserPush()}
            >
              {pushBusy
                ? "Updating…"
                : browserSubscribed
                  ? "Disable browser push"
                  : "Enable browser push"}
            </button>
          ) : undefined
        }
      />

      {error && <div className="settings-error" role="alert">{error}</div>}
      {notice && <p className="settings-notice">{notice}</p>}

      {prefs && (
        <>
          <section className="settings-detail-section">
            <h4>Delivery</h4>
            {!webPushSupported && (
              <p className="notif-inline-note">This browser does not support Web Push notifications.</p>
            )}
            {webPushSupported && browserPermission === "denied" && (
              <p className="notif-inline-note">
                Browser notifications are currently blocked in your browser site settings.
              </p>
            )}
            <div className="notif-settings-stack">
              <div className="notif-settings-row">
                <div>
                  <strong>Push delivery mode</strong>
                  <p>Smart mode skips push while you view the item and waits 20s if you are active elsewhere.</p>
                </div>
                <select
                  aria-label="Push delivery mode"
                  value={prefs.pushMode}
                  disabled={saving}
                  onChange={(event) =>
                    void savePrefs({ pushMode: event.currentTarget.value as NotificationPreferences["pushMode"] })
                  }
                >
                  <option value="smart">Smart (recommended)</option>
                  <option value="always">Always push</option>
                  <option value="off">Push off</option>
                </select>
              </div>

              <div className="notif-settings-row">
                <div>
                  <strong>Quiet hours</strong>
                  <p>Pause non-reminder push notifications during your off hours.</p>
                </div>
                <label className="notif-checkbox-label">
                  <input
                    type="checkbox"
                    checked={prefs.quietHoursEnabled}
                    disabled={saving}
                    onChange={(event) => void savePrefs({ quietHoursEnabled: event.currentTarget.checked })}
                  />
                  <span>Enabled</span>
                </label>
              </div>

              {prefs.quietHoursEnabled && (
                <div className="notif-quiet-grid">
                  <label>
                    <span>From</span>
                    <input
                      type="time"
                      value={prefs.quietHoursStart}
                      disabled={saving}
                      onChange={(event) => void savePrefs({ quietHoursStart: event.currentTarget.value })}
                    />
                  </label>
                  <label>
                    <span>Until</span>
                    <input
                      type="time"
                      value={prefs.quietHoursEnd}
                      disabled={saving}
                      onChange={(event) => void savePrefs({ quietHoursEnd: event.currentTarget.value })}
                    />
                  </label>
                  <label>
                    <span>Time zone</span>
                    <input
                      type="text"
                      value={prefs.timezone}
                      disabled={saving}
                      onBlur={(event) => void savePrefs({ timezone: event.currentTarget.value.trim() || "UTC" })}
                      onChange={(event) => setPrefs({ ...prefs, timezone: event.currentTarget.value })}
                    />
                  </label>
                </div>
              )}
            </div>
          </section>

          <section className="settings-detail-section">
            <h4>Events</h4>
            <p>Pick which activity appears in your Inbox and triggers a push notification.</p>
            <div className="settings-data-table-wrap">
              <div className="settings-data-table notif-channels-grid" role="table">
                <div className="settings-data-table-header" role="row">
                  <span role="columnheader">Notification</span>
                  <span role="columnheader">Inbox</span>
                  <span role="columnheader">Push</span>
                </div>
                <div role="rowgroup">
                  {NOTIFICATION_KIND_ROWS.map((row) => {
                    const ch = prefs.channels[row.kind] ?? { inbox: true, push: true };
                    return (
                      <div key={row.kind} className="settings-data-table-row notif-channel-row" role="row">
                        <span className="settings-data-table-name" role="cell">
                          <strong>{row.label}</strong>
                          <span className="notif-kind-desc">{row.description}</span>
                        </span>
                        <span role="cell">
                          <input
                            type="checkbox"
                            aria-label={`${row.label} inbox`}
                            checked={ch.inbox}
                            disabled={saving}
                            onChange={(event) => toggleKindChannel(row.kind, "inbox", event.currentTarget.checked)}
                          />
                        </span>
                        <span role="cell">
                          <input
                            type="checkbox"
                            aria-label={`${row.label} push`}
                            checked={ch.push}
                            disabled={saving || prefs.pushMode === "off"}
                            onChange={(event) => toggleKindChannel(row.kind, "push", event.currentTarget.checked)}
                          />
                        </span>
                      </div>
                    );
                  })}
                </div>
              </div>
            </div>
          </section>

          {subs && subs.length > 0 && (
            <section className="settings-detail-section">
              <h4>Registered push devices</h4>
              <p>Browsers and mobile devices subscribed to receive push notifications for this account.</p>
              <div className="settings-data-table-wrap">
                <div className="settings-data-table notif-devices-grid" role="table">
                  <div className="settings-data-table-header" role="row">
                    <span role="columnheader">Device</span>
                    <span role="columnheader">Platform</span>
                    <span role="columnheader">Action</span>
                  </div>
                  <div role="rowgroup">
                    {subs.map((sub) => (
                      <div key={sub.id} className="settings-data-table-row" role="row">
                        <span className="settings-data-table-name" role="cell">
                          <strong>{sub.deviceLabel || "Device"}</strong>
                          {sub.deviceId === deviceId && <span className="session-current-badge">This device</span>}
                        </span>
                        <span role="cell">{sub.platform.toUpperCase()}</span>
                        <span role="cell">
                          <button
                            type="button"
                            className="danger"
                            disabled={removingId === sub.id}
                            onClick={() => void removeSubscription(sub.id)}
                          >
                            {removingId === sub.id ? "Removing…" : "Remove"}
                          </button>
                        </span>
                      </div>
                    ))}
                  </div>
                </div>
              </div>
            </section>
          )}
        </>
      )}
    </div>
  );
}

export function SecuritySessionsSettings({ workspaceId }: { workspaceId: string }) {
  const [sessions, setSessions] = React.useState<readonly ActiveSession[] | null>(null);
  const [sessionError, setSessionError] = React.useState<string | null>(null);
  const [sessionNotice, setSessionNotice] = React.useState<string | null>(null);
  const [revokingSessionId, setRevokingSessionId] = React.useState<string | null>(null);
  const [revokingOthers, setRevokingOthers] = React.useState(false);

  const [tokens, setTokens] = React.useState<readonly CliToken[] | null>(null);
  const [tokenError, setTokenError] = React.useState<string | null>(null);
  const [revokingTokenId, setRevokingTokenId] = React.useState<string | null>(null);

  const loadSessions = React.useCallback(async () => {
    setSessionError(null);
    try {
      setSessions(await authService.listSessions());
    } catch (reason) {
      setSessionError(reason instanceof Error ? reason.message : "Could not load active sessions");
    }
  }, []);

  const loadTokens = React.useCallback(async () => {
    setTokenError(null);
    try {
      setTokens(await tableService.cliListTokens());
    } catch (reason) {
      setTokenError(reason instanceof Error ? reason.message : "Could not load CLI logins");
    }
  }, []);

  React.useEffect(() => {
    void loadSessions();
    void loadTokens();
  }, [loadSessions, loadTokens, workspaceId]);

  async function revokeSession(id: string) {
    setRevokingSessionId(id);
    setSessionError(null);
    setSessionNotice(null);
    try {
      await authService.revokeSession(id);
      setSessions((prev) => (prev ? prev.filter((session) => session.id !== id) : prev));
      setSessionNotice("Session signed out.");
    } catch (reason) {
      setSessionError(reason instanceof Error ? reason.message : "Could not revoke session");
    } finally {
      setRevokingSessionId(null);
    }
  }

  async function revokeOtherSessions() {
    setRevokingOthers(true);
    setSessionError(null);
    setSessionNotice(null);
    try {
      const count = await authService.revokeOtherSessions();
      await loadSessions();
      setSessionNotice(
        count === 0
          ? "No other active sessions."
          : `Signed out ${count} other ${count === 1 ? "session" : "sessions"}.`,
      );
    } catch (reason) {
      setSessionError(reason instanceof Error ? reason.message : "Could not revoke other sessions");
    } finally {
      setRevokingOthers(false);
    }
  }

  async function revokeToken(id: string) {
    setRevokingTokenId(id);
    setTokenError(null);
    try {
      await tableService.cliRevokeToken(id);
      setTokens((prev) => (prev ? prev.filter((t) => t.id !== id) : prev));
    } catch (reason) {
      setTokenError(reason instanceof Error ? reason.message : "Could not revoke CLI login");
    } finally {
      setRevokingTokenId(null);
    }
  }

  const otherSessionCount = sessions ? sessions.filter((session) => !session.current).length : 0;

  return (
    <div className="settings-page">
      <SettingsPageHeader
        title="Security & sessions"
        description="Review active browser sessions and CLI tokens signed in as you in this workspace."
      />

      <section className="settings-detail-section">
        <div className="settings-section-head">
          <div>
            <h4>Active sessions</h4>
            <p>Revoking a session signs that device out and removes its push subscriptions.</p>
          </div>
          {otherSessionCount > 0 && (
            <button
              type="button"
              className="danger"
              disabled={revokingOthers}
              onClick={() => void revokeOtherSessions()}
            >
              {revokingOthers
                ? "Signing out…"
                : `Sign out ${otherSessionCount} other ${otherSessionCount === 1 ? "session" : "sessions"}`}
            </button>
          )}
        </div>
        {sessionError && <div className="settings-error" role="alert">{sessionError}</div>}
        {sessionNotice && <p className="settings-notice">{sessionNotice}</p>}
        {sessions === null ? (
          <div className="settings-empty">Loading…</div>
        ) : sessions.length === 0 ? (
          <div className="settings-empty">No active sessions.</div>
        ) : (
          <div className="settings-data-table-wrap">
            <div className="settings-data-table sessions-grid" role="table">
              <div className="settings-data-table-header" role="row">
                <span role="columnheader">Device</span>
                <span role="columnheader">Sign-in</span>
                <span role="columnheader">Last active</span>
                <span role="columnheader">Action</span>
              </div>
              <div role="rowgroup">
                {sessions.map((session) => (
                  <div key={session.id} className="settings-data-table-row cli-token-row" role="row">
                    <span className="settings-data-table-name session-device-cell" role="cell" title={session.userAgent ?? undefined}>
                      <strong>{describeUserAgent(session.userAgent)}</strong>
                      {session.current && <span className="session-current-badge">Current</span>}
                    </span>
                    <span role="cell">{sessionMethodLabel(session)}</span>
                    <span role="cell" title={new Date(session.lastSeenAt).toLocaleString()}>
                      {formatSessionTime(session.lastSeenAt)}
                    </span>
                    <span role="cell">
                      {session.current ? (
                        <span className="session-current-label">This device</span>
                      ) : (
                        <button
                          type="button"
                          className="danger"
                          disabled={revokingSessionId === session.id}
                          onClick={() => void revokeSession(session.id)}
                        >
                          {revokingSessionId === session.id ? "Revoking…" : "Revoke"}
                        </button>
                      )}
                    </span>
                  </div>
                ))}
              </div>
            </div>
          </div>
        )}
      </section>

      <section className="settings-detail-section">
        <h4>CLI logins</h4>
        <p>Active <code>draftet-app</code> CLI tokens signed in as you in this workspace.</p>
        {tokenError && <div className="settings-error" role="alert">{tokenError}</div>}
        {tokens === null ? (
          <div className="settings-empty">Loading…</div>
        ) : tokens.length === 0 ? (
          <div className="settings-empty">
            No active CLI logins. Run <code>npx @draftet/app login</code> to sign in from your terminal.
          </div>
        ) : (
          <div className="settings-data-table-wrap">
            <div className="settings-data-table cli-tokens-grid" role="table">
              <div className="settings-data-table-header" role="row">
                <span role="columnheader">Label</span>
                <span role="columnheader">Token</span>
                <span role="columnheader">Last used</span>
                <span role="columnheader">Action</span>
              </div>
              <div role="rowgroup">
                {tokens.map((t) => (
                  <div key={t.id} className="settings-data-table-row cli-token-row" role="row">
                    <span className="settings-data-table-name" role="cell">
                      <strong>{t.label}</strong>
                    </span>
                    <span role="cell"><code>{t.prefix}…</code></span>
                    <span role="cell">{t.lastUsedAt ? new Date(t.lastUsedAt).toLocaleDateString() : "—"}</span>
                    <span role="cell">
                      <button
                        type="button"
                        className="danger"
                        disabled={revokingTokenId === t.id}
                        onClick={() => void revokeToken(t.id)}
                      >
                        {revokingTokenId === t.id ? "Revoking…" : "Revoke"}
                      </button>
                    </span>
                  </div>
                ))}
              </div>
            </div>
          </div>
        )}
      </section>
    </div>
  );
}
