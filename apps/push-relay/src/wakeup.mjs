const ALLOWED_KEYS = new Set([
  "mode",
  "platform",
  "token",
  "notificationId",
  "workspaceId",
  "serverUrl",
  "badge",
  "collapseKey",
]);

const FORBIDDEN_CONTENT_KEYS = new Set([
  "title",
  "body",
  "snippet",
  "message",
  "text",
  "alert",
  "content",
  "payload",
  "data",
  "actor",
  "targetUrl",
]);

/**
 * Validates that a push relay request is strictly a zero-knowledge wakeup payload.
 * Rejects any content-carrying field so sensitive data can never transit the relay.
 */
export function validateWakeupRequest(raw) {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    return { ok: false, status: 400, error: "invalid_json_object" };
  }

  for (const key of Object.keys(raw)) {
    if (FORBIDDEN_CONTENT_KEYS.has(key)) {
      return {
        ok: false,
        status: 400,
        error: "wakeup_only_violation",
        detail: `Field "${key}" is forbidden in wakeup mode; send only opaque wakeup identifiers.`,
      };
    }
    if (!ALLOWED_KEYS.has(key)) {
      return {
        ok: false,
        status: 400,
        error: "unknown_field",
        detail: `Unexpected field "${key}".`,
      };
    }
  }

  if (raw.mode !== "wakeup") {
    return {
      ok: false,
      status: 400,
      error: "wakeup_only_violation",
      detail: 'Only mode: "wakeup" is supported by this relay.',
    };
  }

  if (raw.platform !== "ios" && raw.platform !== "android") {
    return { ok: false, status: 400, error: "invalid_platform", detail: 'platform must be "ios" or "android".' };
  }

  if (typeof raw.token !== "string" || raw.token.trim().length < 4 || raw.token.length > 4096) {
    return { ok: false, status: 400, error: "invalid_token" };
  }

  if (typeof raw.notificationId !== "string" || raw.notificationId.trim().length === 0 || raw.notificationId.length > 128) {
    return { ok: false, status: 400, error: "invalid_notification_id" };
  }

  if (typeof raw.workspaceId !== "string" || raw.workspaceId.trim().length === 0 || raw.workspaceId.length > 128) {
    return { ok: false, status: 400, error: "invalid_workspace_id" };
  }

  let parsedUrl;
  try {
    parsedUrl = new URL(raw.serverUrl);
  } catch {
    return { ok: false, status: 400, error: "invalid_server_url" };
  }
  if (parsedUrl.protocol !== "https:" && parsedUrl.protocol !== "http:") {
    return { ok: false, status: 400, error: "invalid_server_url" };
  }

  let badge = 0;
  if (raw.badge !== undefined) {
    if (typeof raw.badge !== "number" || !Number.isInteger(raw.badge) || raw.badge < 0 || raw.badge > 99999) {
      return { ok: false, status: 400, error: "invalid_badge" };
    }
    badge = raw.badge;
  }

  let collapseKey = `draftet:${raw.workspaceId}`;
  if (raw.collapseKey !== undefined) {
    if (typeof raw.collapseKey !== "string" || raw.collapseKey.length === 0 || raw.collapseKey.length > 128) {
      return { ok: false, status: 400, error: "invalid_collapse_key" };
    }
    collapseKey = raw.collapseKey;
  }

  return {
    ok: true,
    value: {
      mode: "wakeup",
      platform: raw.platform,
      token: raw.token.trim(),
      notificationId: raw.notificationId.trim(),
      workspaceId: raw.workspaceId.trim(),
      serverUrl: parsedUrl.toString().replace(/\/$/, ""),
      badge,
      collapseKey,
    },
  };
}
