export function localDayKey(value: string | null | undefined): string | null;
export function formatDayLabel(value: string, now?: Date): string;
export function formatFullDateTime(value: string): string;
export function buildMessageLink(origin: string, channelId: string, messageId: string, replyId?: string | null): string;
export function messageIdFromSearch(search: string): string | null;
export function replyIdFromSearch(search: string): string | null;
export function isSafeHref(href: string | undefined | null): boolean;

export type PlainTextToken =
  | { kind: "text"; value: string }
  | { kind: "link"; href: string; label: string };

export function tokenizePlainTextUrls(text: string): PlainTextToken[];

export function replaceMentionsWithSentinels<M extends { userId: string; start: number; length: number; name: string }>(
  body: string,
  mentions: readonly M[] | null | undefined,
): { text: string; tokens: Map<string, M> };

export type SentinelPart<M> =
  | { kind: "text"; value: string }
  | { kind: "mention"; mention: M; key: string };

export function splitSentinelText<M extends { userId: string; start: number; length: number; name: string }>(
  text: string,
  tokens: Map<string, M>,
): SentinelPart<M>[];

export function authorInitials(name: string): string;
export function isCompactFollowUp(
  previous: { authorId: string; insertedAt?: string; deletedAt?: string | null } | null | undefined,
  current: { authorId: string; insertedAt?: string; deletedAt?: string | null },
): boolean;
export function avatarToneIndex(key: string): number;
