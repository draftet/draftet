// Pure formatting, parsing, and epoch-ms conversion helpers for the Date/Time picker.
import { DateTime } from "luxon";

export const DATE_FORMAT_OPTIONS = [
  { value: "iso", label: "YYYY-MM-DD" },
  { value: "us", label: "Month/Day/Year" },
  { value: "european", label: "Day/Month/Year" },
];

export const COMMON_TIMEZONES = [
  "Etc/UTC",
  "Europe/London",
  "Europe/Berlin",
  "Europe/Paris",
  "Europe/Zurich",
  "Europe/Amsterdam",
  "Europe/Madrid",
  "Europe/Stockholm",
  "Europe/Warsaw",
  "Europe/Athens",
  "America/New_York",
  "America/Chicago",
  "America/Denver",
  "America/Los_Angeles",
  "America/Toronto",
  "America/Sao_Paulo",
  "Asia/Dubai",
  "Asia/Kolkata",
  "Asia/Singapore",
  "Asia/Shanghai",
  "Asia/Tokyo",
  "Asia/Seoul",
  "Australia/Sydney",
  "Pacific/Auckland",
];

export function normalizeDateFormat(raw) {
  return raw === "us" || raw === "european" ? raw : "iso";
}

export function dateFormatLabel(dateFormat) {
  const fmt = normalizeDateFormat(dateFormat);
  return DATE_FORMAT_OPTIONS.find((item) => item.value === fmt)?.label ?? "YYYY-MM-DD";
}

export function getLocalTimeZone() {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || "Etc/UTC";
  } catch {
    return "Etc/UTC";
  }
}

export function resolveFieldTimeZone(fieldConfig = {}, localTimeZone = getLocalTimeZone()) {
  if (fieldConfig?.includeTime !== true) return "Etc/UTC";
  return (typeof fieldConfig?.timeZone === "string" && fieldConfig.timeZone) || localTimeZone;
}

export function formatTimeZoneOffset(timeZone, referenceMs) {
  const tz = timeZone || "Etc/UTC";
  if (tz === "Etc/UTC" || tz === "UTC") return "UTC";
  try {
    const safeDate = typeof referenceMs === "number" && Number.isFinite(referenceMs) ? new Date(referenceMs) : new Date();
    const parts = new Intl.DateTimeFormat("en-US", {
      timeZone: tz,
      timeZoneName: "shortOffset",
    }).formatToParts(safeDate);
    const offset = parts.find((p) => p.type === "timeZoneName")?.value;
    return offset || tz;
  } catch {
    return tz;
  }
}

export function buildTimeZoneOptions(currentTimeZone, localTimeZone = getLocalTimeZone(), referenceMs) {
  const seen = new Set();
  const ordered = [];
  const add = (tz) => {
    if (!tz || seen.has(tz)) return;
    if (!DateTime.local().setZone(tz).isValid) return;
    seen.add(tz);
    const offset = formatTimeZoneOffset(tz, referenceMs);
    const city = tz.replace(/^Etc\//, "").replace(/_/g, " ");
    ordered.push({
      value: tz,
      offset,
      label: tz === "Etc/UTC" ? "UTC" : `${offset} · ${city}`,
    });
  };

  add(localTimeZone);
  add(currentTimeZone);
  for (const tz of COMMON_TIMEZONES) add(tz);
  return ordered;
}

export function formatDayKey(dayKey, dateFormat = "iso") {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(String(dayKey ?? ""));
  if (!match) return "";
  const [, y, m, d] = match;
  const fmt = normalizeDateFormat(dateFormat);
  if (fmt === "us") return `${m}/${d}/${y}`;
  if (fmt === "european") return `${d}/${m}/${y}`;
  return `${y}-${m}-${d}`;
}

export function parseDateText(text, dateFormat = "iso") {
  const trimmed = String(text ?? "").trim();
  if (!trimmed) return null;

  const isoMatch = /^(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})$/.exec(trimmed);
  if (isoMatch) {
    return validateCalendarDate(Number(isoMatch[1]), Number(isoMatch[2]), Number(isoMatch[3]));
  }

  const slashMatch = /^(\d{1,2})[-/.](\d{1,2})[-/.](\d{4})$/.exec(trimmed);
  if (slashMatch) {
    const a = Number(slashMatch[1]);
    const b = Number(slashMatch[2]);
    const y = Number(slashMatch[3]);
    const fmt = normalizeDateFormat(dateFormat);
    const preferDayFirst = fmt === "european" || trimmed.includes(".");
    if (preferDayFirst) {
      return validateCalendarDate(y, b, a) ?? validateCalendarDate(y, a, b);
    }
    return validateCalendarDate(y, a, b) ?? validateCalendarDate(y, b, a);
  }

  return null;
}

function validateCalendarDate(year, month, day) {
  if (year < 1 || year > 9999) return null;
  const dt = DateTime.fromObject({ year, month, day }, { zone: "utc" });
  if (!dt.isValid || dt.year !== year || dt.month !== month || dt.day !== day) return null;
  return dt.toISODate();
}

export function parseTimeText(text) {
  const trimmed = String(text ?? "").trim().toLowerCase();
  if (!trimmed) return null;

  const compact = /^(\d{1,2})(\d{2})$/.exec(trimmed);
  if (compact) {
    const h = Number(compact[1]);
    const m = Number(compact[2]);
    if (h >= 0 && h <= 23 && m >= 0 && m <= 59) {
      return `${String(h).padStart(2, "0")}:${String(m).padStart(2, "0")}`;
    }
    return null;
  }

  const match = /^(\d{1,2})(?::(\d{2}))?\s*(am|pm)?$/.exec(trimmed);
  if (!match) return null;
  let h = Number(match[1]);
  const m = match[2] ? Number(match[2]) : 0;
  const meridiem = match[3];
  if (m < 0 || m > 59) return null;
  if (meridiem) {
    if (h < 1 || h > 12) return null;
    if (meridiem === "am") h = h === 12 ? 0 : h;
    else h = h === 12 ? 12 : h + 12;
  } else if (h < 0 || h > 23) {
    return null;
  }
  return `${String(h).padStart(2, "0")}:${String(m).padStart(2, "0")}`;
}

export function stepTimeMinutes(timeText, deltaMinutes) {
  const parsed = parseTimeText(timeText) ?? "09:00";
  const [h, m] = parsed.split(":").map(Number);
  const total = ((h * 60 + m + deltaMinutes) % 1440 + 1440) % 1440;
  const nextH = Math.floor(total / 60);
  const nextM = total % 60;
  return `${String(nextH).padStart(2, "0")}:${String(nextM).padStart(2, "0")}`;
}

export function currentRoundedTime(now = new Date()) {
  const nextHour = (now.getHours() + 1) % 24;
  return `${String(nextHour).padStart(2, "0")}:00`;
}

/** Splits an epoch-ms timestamp into `{ dayKey, time }` in the field's effective timezone (UTC when date-only). */
export function splitEpochMs(epochMs, fieldConfig = {}, localTimeZone = getLocalTimeZone()) {
  if (typeof epochMs !== "number" || !Number.isFinite(epochMs)) {
    return { dayKey: "", time: "" };
  }
  const includeTime = fieldConfig?.includeTime === true;
  const zone = resolveFieldTimeZone(fieldConfig, localTimeZone);
  const dt = DateTime.fromMillis(epochMs, { zone });
  if (!dt.isValid) return { dayKey: "", time: "" };
  return {
    dayKey: dt.toFormat("yyyy-MM-dd"),
    time: includeTime ? dt.toFormat("HH:mm") : "",
  };
}

/** Combines a calendar `dayKey` and optional `time` into integer UTC epoch milliseconds. */
export function buildEpochMs(dayKey, time, fieldConfig = {}, localTimeZone = getLocalTimeZone()) {
  if (!dayKey) return null;
  const includeTime = fieldConfig?.includeTime === true;
  if (!includeTime) {
    const dt = DateTime.fromISO(`${dayKey}T00:00:00`, { zone: "Etc/UTC" });
    return dt.isValid ? dt.toMillis() : null;
  }
  const zone = resolveFieldTimeZone(fieldConfig, localTimeZone);
  const cleanTime = parseTimeText(time) ?? "09:00";
  const dt = DateTime.fromISO(`${dayKey}T${cleanTime}`, { zone });
  return dt.isValid ? dt.toMillis() : null;
}

/** Formats an epoch-ms `datetime` cell value according to the column's `dateFormat`, `includeTime`, and `timeZone`. */
export function formatDateCellDisplay(value, fieldConfig = {}, localTimeZone = getLocalTimeZone()) {
  if (typeof value !== "number" || !Number.isFinite(value)) return "";
  const dateFormat = normalizeDateFormat(fieldConfig?.dateFormat);
  const includeTime = fieldConfig?.includeTime === true;
  const { dayKey, time } = splitEpochMs(value, fieldConfig, localTimeZone);
  if (!dayKey) return "";
  const dateText = formatDayKey(dayKey, dateFormat);
  return includeTime && time ? `${dateText} ${time}` : dateText;
}
