import assert from "node:assert/strict";
import test from "node:test";
import {
  authorInitials,
  avatarToneIndex,
  buildMessageLink,
  formatDayLabel,
  formatFullDateTime,
  isCompactFollowUp,
  isSafeHref,
  localDayKey,
  messageIdFromSearch,
  replaceMentionsWithSentinels,
  splitSentinelText,
  tokenizePlainTextUrls,
} from "./conversationHelpers.mjs";

test("day keys and day separator labels distinguish today, yesterday, and older dates", () => {
  const now = new Date(2026, 11, 18, 15, 30, 0);
  const today = new Date(2026, 11, 18, 9, 0, 0).toISOString();
  const yesterday = new Date(2026, 11, 17, 22, 15, 0).toISOString();
  const lastYear = new Date(2025, 4, 3, 12, 0, 0).toISOString();

  assert.equal(localDayKey(today), "2026-12-18");
  assert.equal(localDayKey(yesterday), "2026-12-17");
  assert.equal(localDayKey("not-a-date"), null);

  assert.equal(formatDayLabel(today, now), "Today");
  assert.equal(formatDayLabel(yesterday, now), "Yesterday");
  assert.match(formatDayLabel(lastYear, now), /2025/);
  assert.ok(formatFullDateTime(today).length > 8);
});

test("builds and parses shareable message deep links", () => {
  const url = buildMessageLink("https://app.example.com/", "chan-1", "msg-42");
  assert.equal(url, "https://app.example.com/p/chan-1?message=msg-42");

  const parsed = new URL(url);
  assert.equal(messageIdFromSearch(parsed.search), "msg-42");
  assert.equal(messageIdFromSearch("?message=%20%20"), null);
  assert.equal(messageIdFromSearch(""), null);
});

test("checks safe hrefs and linkifies plain text URLs without trailing punctuation", () => {
  assert.equal(isSafeHref("https://example.com/a"), true);
  assert.equal(isSafeHref("http://example.com"), true);
  assert.equal(isSafeHref("mailto:test@example.com"), true);
  assert.equal(isSafeHref("/p/abc-123?message=def"), true);
  assert.equal(isSafeHref("javascript:alert(1)"), false);
  assert.equal(isSafeHref("data:text/html,hi"), false);

  const tokens = tokenizePlainTextUrls("See https://example.com/docs_(v2). Also (https://draftet.local/p/1?message=2)!");
  assert.deepEqual(tokens, [
    { kind: "text", value: "See " },
    { kind: "link", href: "https://example.com/docs_(v2)", label: "https://example.com/docs_(v2)" },
    { kind: "text", value: ". Also (" },
    { kind: "link", href: "https://draftet.local/p/1?message=2", label: "https://draftet.local/p/1?message=2" },
    { kind: "text", value: ")!" },
  ]);
});

test("preserves mentions through sentinel replacement and splitting", () => {
  const body = "Hey @Alice_Smith and **@Bob**, check this";
  const mentions = [
    { userId: "u1", start: 4, length: 12, name: "Alice_Smith" },
    { userId: "u2", start: 23, length: 4, name: "Bob" },
  ];

  const { text, tokens } = replaceMentionsWithSentinels(body, mentions);
  assert.equal(tokens.size, 2);
  assert.ok(!text.includes("@Alice_Smith"));
  assert.ok(text.includes("**"));

  const parts = splitSentinelText(text, tokens);
  assert.equal(parts.filter((part) => part.kind === "mention").length, 2);
  assert.equal(parts[1].kind === "mention" && parts[1].mention.name, "Alice_Smith");
  assert.equal(parts[3].kind === "mention" && parts[3].mention.name, "Bob");
});

test("computes author initials cleanly", () => {
  assert.equal(authorInitials("Alice Smith"), "AS");
  assert.equal(authorInitials("Ada"), "AD");
  assert.equal(authorInitials("  "), "?");
});

test("groups consecutive same-author messages within 5 minutes on the same day", () => {
  const t0 = new Date(2026, 11, 18, 10, 0, 0).toISOString();
  const t2m = new Date(2026, 11, 18, 10, 2, 0).toISOString();
  const t10m = new Date(2026, 11, 18, 10, 10, 0).toISOString();
  const prevDay = new Date(2026, 11, 17, 23, 59, 0).toISOString();

  assert.equal(isCompactFollowUp({ authorId: "u1", insertedAt: t0 }, { authorId: "u1", insertedAt: t2m }), true);
  assert.equal(isCompactFollowUp({ authorId: "u1", insertedAt: t0 }, { authorId: "u2", insertedAt: t2m }), false);
  assert.equal(isCompactFollowUp({ authorId: "u1", insertedAt: t0 }, { authorId: "u1", insertedAt: t10m }), false);
  assert.equal(isCompactFollowUp({ authorId: "u1", insertedAt: prevDay }, { authorId: "u1", insertedAt: t0 }), false);
  assert.equal(
    isCompactFollowUp({ authorId: "u1", insertedAt: t0, deletedAt: t0 }, { authorId: "u1", insertedAt: t2m }),
    false,
  );
  assert.ok(avatarToneIndex("u1") >= 0 && avatarToneIndex("u1") < 6);
});
