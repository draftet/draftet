import React from "react";
import { appIcons } from "../icons";
import {
  buildEpochMs,
  buildTimeZoneOptions,
  currentRoundedTime,
  DATE_FORMAT_OPTIONS,
  dateFormatLabel,
  formatDayKey,
  formatTimeZoneOffset,
  getLocalTimeZone,
  normalizeDateFormat,
  parseDateText,
  parseTimeText,
  resolveFieldTimeZone,
  splitEpochMs,
  stepTimeMinutes,
  type DateFormatKind,
} from "../datePicker.mjs";
import { buildCalendarMonth, parseDayKey, todayDayKey } from "../tableLayouts.mjs";
import { AppIcon } from "./AppIcon";

const MINI_WEEKDAYS = ["Mo", "Tu", "We", "Th", "Fr", "Sa", "Su"];

function formatMonthTitle(year: number, monthIndex: number): string {
  const dt = new Date(Date.UTC(year, monthIndex, 1));
  return dt.toLocaleDateString(undefined, { month: "short", year: "numeric", timeZone: "UTC" });
}

function monthFromDayKey(dayKey: string): { year: number; monthIndex: number } {
  const dt = parseDayKey(dayKey) ?? parseDayKey(todayDayKey())!;
  return { year: dt.getUTCFullYear(), monthIndex: dt.getUTCMonth() };
}

const REMINDER_OPTIONS: Array<{ value: string; label: string }> = [
  { value: "", label: "None" },
  { value: "0", label: "At time of event" },
  { value: "15", label: "15 minutes before" },
  { value: "60", label: "1 hour before" },
  { value: "1440", label: "1 day before" },
  { value: "10080", label: "1 week before" },
];

function reminderOffsetLabel(offsetMinutes: number | null | undefined): string {
  if (offsetMinutes === null || offsetMinutes === undefined) return "None";
  return REMINDER_OPTIONS.find((opt) => opt.value === String(offsetMinutes))?.label ?? `${offsetMinutes}m before`;
}

export function DateTimePicker({
  fieldName,
  value,
  fieldConfig,
  disabled,
  canEditConfig,
  reminderOffset,
  onChange,
  onChangeFieldConfig,
  onChangeReminder,
  onClose,
}: {
  fieldName: string;
  value?: number | null;
  fieldConfig: Record<string, unknown>;
  disabled: boolean;
  canEditConfig: boolean;
  reminderOffset?: number | null;
  onChange: (next: number | null) => void;
  onChangeFieldConfig?: (nextConfig: Record<string, unknown>) => void;
  onChangeReminder?: (offsetMinutes: number | null, targetAtMs: number | null) => void;
  onClose: () => void;
}) {
  const localTimeZone = React.useMemo(() => getLocalTimeZone(), []);
  const today = React.useMemo(() => todayDayKey(), []);
  const dateFormat = normalizeDateFormat(fieldConfig?.dateFormat);
  const includeTime = fieldConfig?.includeTime === true;
  const activeTimeZone = resolveFieldTimeZone(fieldConfig, localTimeZone);

  const [epochMs, setEpochMs] = React.useState<number | null>(() =>
    typeof value === "number" && Number.isFinite(value) ? value : null,
  );
  const split = React.useMemo(
    () => splitEpochMs(epochMs, fieldConfig, localTimeZone),
    [epochMs, fieldConfig, localTimeZone],
  );
  const [viewMonth, setViewMonth] = React.useState<{ year: number; monthIndex: number }>(() =>
    monthFromDayKey(split.dayKey || today),
  );
  const [dateInput, setDateInput] = React.useState(() => formatDayKey(split.dayKey, dateFormat));
  const [timeInput, setTimeInput] = React.useState(() => split.time);
  const lastCommittedRef = React.useRef<number | null>(
    typeof value === "number" && Number.isFinite(value) ? value : null,
  );

  React.useEffect(() => {
    const incoming = typeof value === "number" && Number.isFinite(value) ? value : null;
    if (incoming === lastCommittedRef.current) return;
    lastCommittedRef.current = incoming;
    setEpochMs(incoming);
  }, [value]);

  React.useEffect(() => {
    setDateInput(formatDayKey(split.dayKey, dateFormat));
    setTimeInput(split.time);
  }, [split.dayKey, split.time, dateFormat]);

  React.useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        event.stopPropagation();
        onClose();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [onClose]);

  const calendarDays = React.useMemo(
    () => buildCalendarMonth(viewMonth.year, viewMonth.monthIndex),
    [viewMonth.year, viewMonth.monthIndex],
  );

  const tzOptions = React.useMemo(
    () => buildTimeZoneOptions(activeTimeZone, localTimeZone, epochMs ?? undefined),
    [activeTimeZone, localTimeZone, epochMs],
  );

  function commitMs(nextMs: number | null) {
    setEpochMs(nextMs);
    if (nextMs === lastCommittedRef.current) return;
    lastCommittedRef.current = nextMs;
    onChange(nextMs);
  }

  function stepMonth(delta: -1 | 1) {
    setViewMonth((cur) => {
      const next = new Date(Date.UTC(cur.year, cur.monthIndex + delta, 1));
      return { year: next.getUTCFullYear(), monthIndex: next.getUTCMonth() };
    });
  }

  function pickCalendarDay(dayKey: string) {
    if (disabled) return;
    const nextTime = includeTime ? split.time || currentRoundedTime() : "";
    const nextMs = buildEpochMs(dayKey, nextTime, fieldConfig, localTimeZone);
    if (nextMs !== null) commitMs(nextMs);
  }

  function selectToday() {
    if (disabled) return;
    setViewMonth(monthFromDayKey(today));
    if (includeTime) {
      commitMs(Date.now());
    } else {
      const nextMs = buildEpochMs(today, "", fieldConfig, localTimeZone);
      if (nextMs !== null) commitMs(nextMs);
    }
  }

  function commitDateText() {
    const parsed = parseDateText(dateInput, dateFormat);
    if (!parsed) {
      setDateInput(formatDayKey(split.dayKey, dateFormat));
      return;
    }
    setViewMonth(monthFromDayKey(parsed));
    const nextTime = includeTime ? split.time || currentRoundedTime() : "";
    const nextMs = buildEpochMs(parsed, nextTime, fieldConfig, localTimeZone);
    if (nextMs !== null) commitMs(nextMs);
  }

  function commitTimeText(overrideText?: string) {
    const parsed = parseTimeText(overrideText ?? timeInput);
    if (!parsed) {
      setTimeInput(split.time);
      return;
    }
    const dayKey = split.dayKey || today;
    const nextMs = buildEpochMs(dayKey, parsed, fieldConfig, localTimeZone);
    if (nextMs !== null) commitMs(nextMs);
  }

  function handleTimeKeyDown(event: React.KeyboardEvent<HTMLInputElement>) {
    if (event.key === "Enter") {
      event.preventDefault();
      commitTimeText();
      return;
    }
    if (event.key === "ArrowUp" || event.key === "ArrowDown") {
      event.preventDefault();
      const stepped = stepTimeMinutes(timeInput, event.key === "ArrowUp" ? 15 : -15);
      setTimeInput(stepped);
      commitTimeText(stepped);
    }
  }

  function updateConfig(patch: Record<string, unknown>) {
    if (!canEditConfig || disabled || !onChangeFieldConfig) return;
    const nextConfig: Record<string, unknown> = {
      dateFormat,
      includeTime,
      ...(typeof fieldConfig?.timeZone === "string" && fieldConfig.timeZone
        ? { timeZone: fieldConfig.timeZone }
        : {}),
      ...patch,
    };
    if (nextConfig.timeZone === undefined || nextConfig.timeZone === "") {
      delete nextConfig.timeZone;
    }
    onChangeFieldConfig(nextConfig);
  }

  function handleClear() {
    if (disabled) return;
    lastCommittedRef.current = null;
    setEpochMs(null);
    onChange(null);
    onClose();
  }

  const datePlaceholder =
    dateFormat === "us" ? "MM/DD/YYYY" : dateFormat === "european" ? "DD/MM/YYYY" : "YYYY-MM-DD";
  const tzOffsetLabel = formatTimeZoneOffset(activeTimeZone, epochMs ?? undefined);

  return (
    <div className="date-picker-content" role="dialog" aria-label={`${fieldName} picker`}>
      <div className="date-picker-inputs">
        <div className="date-picker-pill" data-active="true">
          <input
            type="text"
            className="date-picker-date-input"
            aria-label={`${fieldName} date`}
            placeholder={datePlaceholder}
            value={dateInput}
            disabled={disabled}
            onChange={(event) => setDateInput(event.currentTarget.value)}
            onBlur={commitDateText}
            onKeyDown={(event) => {
              if (event.key === "Enter") {
                event.preventDefault();
                commitDateText();
              }
            }}
          />
          {includeTime && (
            <>
              <span className="date-picker-pill-sep" aria-hidden="true" />
              <input
                type="text"
                className="date-picker-time-input"
                aria-label={`${fieldName} time`}
                placeholder="09:00"
                value={timeInput}
                disabled={disabled}
                onChange={(event) => setTimeInput(event.currentTarget.value)}
                onBlur={() => commitTimeText()}
                onKeyDown={handleTimeKeyDown}
              />
            </>
          )}
        </div>
      </div>

      <div className="date-picker-cal">
        <div className="date-picker-cal-head">
          <strong className="date-picker-month">{formatMonthTitle(viewMonth.year, viewMonth.monthIndex)}</strong>
          <div className="date-picker-cal-nav">
            <button type="button" className="date-picker-today-btn" disabled={disabled} onClick={selectToday}>
              {includeTime ? "Now" : "Today"}
            </button>
            <button type="button" className="date-picker-nav-btn" aria-label="Previous month" onClick={() => stepMonth(-1)}>
              <AppIcon icon={appIcons.chevronLeft} size={14} />
            </button>
            <button type="button" className="date-picker-nav-btn" aria-label="Next month" onClick={() => stepMonth(1)}>
              <AppIcon icon={appIcons.chevronRight} size={14} />
            </button>
          </div>
        </div>

        <div className="date-picker-weekdays">
          {MINI_WEEKDAYS.map((wd) => (
            <span key={wd}>{wd}</span>
          ))}
        </div>

        <div className="date-picker-days">
          {calendarDays.map((day) => {
            const isSelected = Boolean(split.dayKey && day.dayKey === split.dayKey);
            const isToday = day.dayKey === today;
            return (
              <button
                key={day.dayKey}
                type="button"
                className="date-picker-day"
                disabled={disabled}
                aria-label={day.dayKey}
                aria-pressed={isSelected}
                data-outside={!day.inMonth ? "true" : undefined}
                data-today={isToday ? "true" : undefined}
                data-selected={isSelected ? "true" : undefined}
                onClick={() => pickCalendarDay(day.dayKey)}
              >
                <span>{day.dayOfMonth}</span>
              </button>
            );
          })}
        </div>
      </div>

      <div className="date-picker-rows">
        <label className="date-picker-select-row" data-disabled={!canEditConfig || disabled ? "true" : undefined}>
          <span>Date format</span>
          <span className="date-picker-select-value">
            <span>{dateFormatLabel(dateFormat)}</span>
            {canEditConfig && !disabled && <AppIcon icon={appIcons.chevronRight} size={13} />}
            {canEditConfig && !disabled && onChangeFieldConfig && (
              <select
                aria-label="Date format"
                value={dateFormat}
                onChange={(event) => updateConfig({ dateFormat: event.currentTarget.value as DateFormatKind })}
              >
                {DATE_FORMAT_OPTIONS.map((opt) => (
                  <option key={opt.value} value={opt.value}>
                    {opt.label}
                  </option>
                ))}
              </select>
            )}
          </span>
        </label>

        <button
          type="button"
          className="date-picker-toggle-row"
          role="switch"
          aria-checked={includeTime}
          disabled={disabled || !canEditConfig}
          onClick={() => updateConfig({ includeTime: !includeTime })}
        >
          <span>Include time</span>
          <span className="date-picker-switch" data-checked={includeTime ? "true" : undefined}>
            <span className="date-picker-switch-knob" />
          </span>
        </button>

        {includeTime && (
          <label className="date-picker-select-row" data-disabled={!canEditConfig || disabled ? "true" : undefined}>
            <span>Time zone</span>
            <span className="date-picker-select-value">
              <span>{tzOffsetLabel}</span>
              {canEditConfig && !disabled && <AppIcon icon={appIcons.chevronRight} size={13} />}
              {canEditConfig && !disabled && onChangeFieldConfig && (
                <select
                  aria-label="Time zone"
                  value={activeTimeZone}
                  onChange={(event) => updateConfig({ timeZone: event.currentTarget.value })}
                >
                  {tzOptions.map((tz) => (
                    <option key={tz.value} value={tz.value}>
                      {tz.label}
                    </option>
                  ))}
                </select>
              )}
            </span>
          </label>
        )}

        {onChangeReminder && (
          <label className="date-picker-select-row" data-disabled={epochMs === null ? "true" : undefined}>
            <span className="date-picker-reminder-label">
              <AppIcon icon={appIcons.bell} size={13} />
              <span>Remind</span>
            </span>
            <span className="date-picker-select-value">
              <span>{reminderOffsetLabel(reminderOffset)}</span>
              {epochMs !== null && <AppIcon icon={appIcons.chevronRight} size={13} />}
              {epochMs !== null && (
                <select
                  aria-label="Reminder"
                  value={reminderOffset === null || reminderOffset === undefined ? "" : String(reminderOffset)}
                  onChange={(event) => {
                    const raw = event.currentTarget.value;
                    onChangeReminder(raw === "" ? null : Number(raw), epochMs);
                  }}
                >
                  {REMINDER_OPTIONS.map((opt) => (
                    <option key={opt.value || "none"} value={opt.value}>
                      {opt.label}
                    </option>
                  ))}
                </select>
              )}
            </span>
          </label>
        )}
      </div>

      <div className="date-picker-footer">
        <button
          type="button"
          className="date-picker-clear"
          disabled={disabled || epochMs === null}
          onClick={handleClear}
        >
          Clear
        </button>
      </div>
    </div>
  );
}
