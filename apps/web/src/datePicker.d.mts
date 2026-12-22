export type DateFormatKind = "iso" | "us" | "european";

export const DATE_FORMAT_OPTIONS: ReadonlyArray<{ value: DateFormatKind; label: string }>;
export const COMMON_TIMEZONES: readonly string[];

export function normalizeDateFormat(raw: unknown): DateFormatKind;
export function dateFormatLabel(dateFormat: unknown): string;
export function getLocalTimeZone(): string;
export function resolveFieldTimeZone(fieldConfig?: Record<string, unknown>, localTimeZone?: string): string;
export function formatTimeZoneOffset(timeZone?: string, referenceMs?: number): string;
export function buildTimeZoneOptions(
  currentTimeZone?: string,
  localTimeZone?: string,
  referenceMs?: number,
): Array<{ value: string; offset: string; label: string }>;

export function formatDayKey(dayKey: string, dateFormat?: unknown): string;
export function parseDateText(text: string, dateFormat?: unknown): string | null;
export function parseTimeText(text: string): string | null;
export function stepTimeMinutes(timeText: string, deltaMinutes: number): string;
export function currentRoundedTime(now?: Date): string;

export function splitEpochMs(
  epochMs: number | null | undefined,
  fieldConfig?: Record<string, unknown>,
  localTimeZone?: string,
): { dayKey: string; time: string };

export function buildEpochMs(
  dayKey: string,
  time: string,
  fieldConfig?: Record<string, unknown>,
  localTimeZone?: string,
): number | null;

export function formatDateCellDisplay(
  value: number | null | undefined,
  fieldConfig?: Record<string, unknown>,
  localTimeZone?: string,
): string;
