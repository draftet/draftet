---
title: Troubleshooting
description: Diagnose and fix sync failures, Offline storage off warnings, conflict markers, SSO errors, missing push notifications, and slow tables.
---

## The sidebar says "Offline storage off"

The browser blocked local SQLite (OPFS) storage, so unsent edits will be lost if you close the tab.

- Verify the URL uses `https://` (or `localhost`). Browsers block OPFS on plain `http://` hosts. See [Reverse proxy and HTTPS](/docs/self-hosting/#reverse-proxy-and-https).
- Avoid private/incognito browsing windows.
- Confirm site storage is not blocked in browser settings.

## Sidebar shows "unsaved"

The server rejected one or more queued offline edits (typically because your permission on the resource changed while offline). Click **unsaved** at the bottom of the sidebar to inspect the rejection reason, retry, copy your content, or discard the edit.

## Table cell shows a `!` marker

Another user edited the same cell while you were offline. Click **`!`** to compare the server value with yours and pick **Keep current** or **Use mine**.

## Offline edits are missing from a page

Check your **Inbox**:

- **Edit conflict:** your edits were saved to a branch. Open it and click **Merge into original** to [resolve conflicts](/docs/offline-and-branches/#merging-and-resolving-conflicts).
- **Page deleted while offline:** your edits were preserved in **Private** under a page prefixed with **Recovered:**.

## Sign-in and SSO failures

- **Password rejected:** the workspace may enforce [Require SSO](/docs/permissions-and-sso/#enforce-sso-require-sso). Enter the workspace slug and click **Continue with SSO**.
- **Session expired or revoked:** sign in again (sessions can be revoked per device under **Settings → Security & sessions** or by an admin).
- **SSO failing for everyone:** confirm the **Redirect URI** in **Settings → Authentication** matches your IdP configuration verbatim, verify your IdP returns a verified email claim, and run **Test connection**. Workspace owners always retain password login as a fallback.

## Push notifications not arriving

- Check **Settings → Notifications** to verify push is not set to **Push off** and quiet hours are not active (personal date reminders bypass quiet hours).
- In browsers, **Enable browser push** requires `https://` and browser notification permission.
- Test while Draftet is closed: active sessions suppress push for the current screen and wait 20 seconds unless **Always push** is selected.
- Mobile wakeup push requires a configured [push relay](/docs/self-hosting/#push-notifications) on self-hosted instances.

## Slow table views

Click the **No index** or **Partial index** badge above the table to add Draftet's suggested index, or define one manually under [Query indexes](/docs/tables-and-views/#query-indexes).

## Error dialog shows a request ID

Send the request ID to your server administrator to search application logs (`docker compose logs app | grep <request_id>`).
