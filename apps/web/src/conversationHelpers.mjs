/**
 * Pure formatting and URL helpers for channel messages (`ConversationView.tsx`).
 */

/** @param {string | null | undefined} value */
export function localDayKey(value) {
  if (!value) return null;
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return null;
  const year = date.getFullYear();
  const month = String(date.getMonth() + 1).padStart(2, "0");
  const day = String(date.getDate()).padStart(2, "0");
  return `${year}-${month}-${day}`;
}

/**
 * Day separator label (`Today`, `Yesterday`, or formatted date).
 * @param {string} value
 * @param {Date} [now]
 */
export function formatDayLabel(value, now = new Date()) {
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return value;

  const targetStart = new Date(date.getFullYear(), date.getMonth(), date.getDate());
  const todayStart = new Date(now.getFullYear(), now.getMonth(), now.getDate());
  const diffDays = Math.round((todayStart.getTime() - targetStart.getTime()) / 86_400_000);

  if (diffDays === 0) return "Today";
  if (diffDays === 1) return "Yesterday";

  return new Intl.DateTimeFormat(
    undefined,
    date.getFullYear() === now.getFullYear()
      ? { weekday: "short", month: "short", day: "numeric" }
      : { month: "short", day: "numeric", year: "numeric" },
  ).format(date);
}

/**
 * Full timestamp for hover tooltips on `<time title={...}>`.
 * @param {string} value
 */
export function formatFullDateTime(value) {
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return value;
  return new Intl.DateTimeFormat(undefined, {
    dateStyle: "full",
    timeStyle: "medium",
  }).format(date);
}

/**
 * Builds a shareable URL pointing to a specific message (or thread reply) in a channel.
 * @param {string} origin
 * @param {string} channelId
 * @param {string} messageId
 * @param {string | null} [replyId]
 */
export function buildMessageLink(origin, channelId, messageId, replyId = null) {
  const base = origin.replace(/\/+$/, "");
  const params = new URLSearchParams({ message: messageId });
  if (replyId) params.set("reply", replyId);
  return `${base}/p/${encodeURIComponent(channelId)}?${params.toString()}`;
}

/**
 * Reads `?message=<id>` from a URL search string, returning `null` if absent or blank.
 * @param {string} search
 */
export function messageIdFromSearch(search) {
  if (!search) return null;
  const value = new URLSearchParams(search).get("message")?.trim() ?? "";
  return value.length > 0 ? value : null;
}

/**
 * Reads `?reply=<id>` from a URL search string, returning `null` if absent or blank.
 * @param {string} search
 */
export function replyIdFromSearch(search) {
  if (!search) return null;
  const value = new URLSearchParams(search).get("reply")?.trim() ?? "";
  return value.length > 0 ? value : null;
}

/**
 * Checks whether a link `href` is safe to render as a clickable anchor.
 * Allows `http:`, `https:`, `mailto:`, and internal `/p/...` paths.
 * @param {string | undefined | null} href
 */
export function isSafeHref(href) {
  if (!href || typeof href !== "string") return false;
  const trimmed = href.trim();
  if (/^\/p\/[^/?#]+/.test(trimmed)) return true;
  return /^(https?:|mailto:)/i.test(trimmed);
}

const PLAIN_URL_RE = /https?:\/\/[^\s<>()]+(?:\([^\s<>()]*\)[^\s<>()]*)*/gi;

/**
 * Splits plain text into literal text runs and safe clickable `http(s)` links,
 * stripping trailing sentence punctuation from URLs.
 * @param {string} text
 * @returns {Array<{ kind: "text", value: string } | { kind: "link", href: string, label: string }>}
 */
export function tokenizePlainTextUrls(text) {
  if (!text || (!text.includes("http://") && !text.includes("https://") && !text.includes("HTTP://") && !text.includes("HTTPS://"))) {
    return text ? [{ kind: "text", value: text }] : [];
  }

  /** @type {Array<{ kind: "text", value: string } | { kind: "link", href: string, label: string }>} */
  const parts = [];
  let lastIndex = 0;
  PLAIN_URL_RE.lastIndex = 0;

  let match;
  while ((match = PLAIN_URL_RE.exec(text)) !== null) {
    const start = match.index;
    let raw = match[0];
    while (raw.length > 0 && /[.,;:!?'"\]]$/.test(raw)) {
      raw = raw.slice(0, -1);
    }
    while (raw.endsWith(")") && countChar(raw, "(") < countChar(raw, ")")) {
      raw = raw.slice(0, -1);
    }

    if (start > lastIndex) {
      parts.push({ kind: "text", value: text.slice(lastIndex, start) });
    }
    if (isSafeHref(raw)) {
      parts.push({ kind: "link", href: raw, label: raw });
    } else {
      parts.push({ kind: "text", value: raw });
    }
    lastIndex = start + raw.length;
    PLAIN_URL_RE.lastIndex = lastIndex;
  }

  if (lastIndex < text.length) {
    parts.push({ kind: "text", value: text.slice(lastIndex) });
  }
  return parts;
}

/**
 * @param {string} value
 * @param {string} ch
 */
function countChar(value, ch) {
  let count = 0;
  for (let i = 0; i < value.length; i += 1) {
    if (value[i] === ch) count += 1;
  }
  return count;
}

const SENTINEL_START = "\uE000";
const SENTINEL_END = "\uE001";

/**
 * Replaces validated mention ranges with unique sentinel markers so Markdown parsing
 * preserves them cleanly without letting markdown emphasis/syntax break mentions.
 *
 * @template {{ userId: string, start: number, length: number, name: string }} M
 * @param {string} body
 * @param {readonly M[] | null | undefined} mentions
 * @returns {{ text: string, tokens: Map<string, M> }}
 */
export function replaceMentionsWithSentinels(body, mentions) {
  /** @type {Map<string, M>} */
  const tokens = new Map();
  if (!mentions || mentions.length === 0) return { text: body, tokens };

  const sorted = [...mentions]
    .filter((m) => m.start >= 0 && m.length > 0 && m.start + m.length <= body.length)
    .sort((left, right) => left.start - right.start);

  if (sorted.length === 0) return { text: body, tokens };

  // Pick a prefix that cannot collide with anything already in `body`.
  let prefix = "M";
  while (body.includes(`${SENTINEL_START}${prefix}`)) {
    prefix += "X";
  }

  let out = "";
  let cursor = 0;
  let index = 0;
  for (const mention of sorted) {
    if (mention.start < cursor) continue;
    if (mention.start > cursor) out += body.slice(cursor, mention.start);
    const key = `${SENTINEL_START}${prefix}${index}${SENTINEL_END}`;
    tokens.set(key, mention);
    out += key;
    cursor = mention.start + mention.length;
    index += 1;
  }
  if (cursor < body.length) out += body.slice(cursor);

  return { text: out, tokens };
}

const SENTINEL_RE = /(\uE000[MX]+\d+\uE001)/g;

/**
 * Splits text containing mention sentinel tokens back into plain text and mention entries.
 *
 * @template {{ userId: string, start: number, length: number, name: string }} M
 * @param {string} text
 * @param {Map<string, M>} tokens
 * @returns {Array<{ kind: "text", value: string } | { kind: "mention", mention: M, key: string }>}
 */
export function splitSentinelText(text, tokens) {
  if (!text) return [];
  if (tokens.size === 0 || !text.includes(SENTINEL_START)) {
    return [{ kind: "text", value: text }];
  }

  /** @type {Array<{ kind: "text", value: string } | { kind: "mention", mention: M, key: string }>} */
  const parts = [];
  for (const chunk of text.split(SENTINEL_RE)) {
    if (!chunk) continue;
    const mention = tokens.get(chunk);
    if (mention) {
      parts.push({ kind: "mention", mention, key: chunk });
    } else {
      parts.push({ kind: "text", value: chunk });
    }
  }
  return parts;
}

/**
 * 1-2 uppercase initials for an author avatar.
 * @param {string} name
 */
export function authorInitials(name) {
  const words = (name || "").trim().split(/\s+/).filter(Boolean);
  if (words.length === 0) return "?";
  if (words.length === 1) return words[0].slice(0, 2).toUpperCase();
  return `${words[0][0]}${words[words.length - 1][0]}`.toUpperCase();
}

const COMPACT_WINDOW_MS = 5 * 60 * 1000;

/**
 * Whether `current` can render as a Slack-style compact follow-up row under `previous`
 * (same author, same day, within 5 minutes, neither deleted).
 * @param {{ authorId: string, insertedAt?: string, deletedAt?: string | null } | null | undefined} previous
 * @param {{ authorId: string, insertedAt?: string, deletedAt?: string | null }} current
 */
export function isCompactFollowUp(previous, current) {
  if (!previous || previous.deletedAt || current.deletedAt) return false;
  if (previous.authorId !== current.authorId) return false;
  if (!previous.insertedAt || !current.insertedAt) return false;
  if (localDayKey(previous.insertedAt) !== localDayKey(current.insertedAt)) return false;
  const delta = Date.parse(current.insertedAt) - Date.parse(previous.insertedAt);
  return Number.isFinite(delta) && delta >= 0 && delta <= COMPACT_WINDOW_MS;
}

/**
 * Stable 0..5 tone bucket for an author's fallback avatar tile.
 * @param {string} key
 */
export function avatarToneIndex(key) {
  let hash = 0;
  for (let i = 0; i < key.length; i += 1) {
    hash = (hash * 31 + key.charCodeAt(i)) | 0;
  }
  return Math.abs(hash) % 6;
}
