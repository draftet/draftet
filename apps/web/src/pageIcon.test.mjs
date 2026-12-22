import assert from "node:assert/strict";
import test from "node:test";
import { firstGrapheme, formatIcon, graphemes, isEmoji, parseIcon, rememberIcon, truncateGraphemes } from "./pageIcon.mjs";

test("emoji made of several code points are one character", () => {
  assert.deepEqual(graphemes("a👨‍👩‍👧🇩🇪"), ["a", "👨‍👩‍👧", "🇩🇪"]);
  assert.equal(firstGrapheme("👍🏽 nice"), "👍🏽");
  assert.equal(truncateGraphemes("🇩🇪🇫🇷🇮🇹", 2), "🇩🇪🇫🇷");
  assert.equal(firstGrapheme(""), "");
});

test("only a single emoji is an emoji", () => {
  assert.equal(isEmoji("🚀"), true);
  assert.equal(isEmoji("👨‍👩‍👧"), true);
  assert.equal(isEmoji("🇩🇪"), true);
  assert.equal(isEmoji("1️⃣"), true);
  assert.equal(isEmoji("🚀🚀"), false);
  assert.equal(isEmoji("a"), false);
  assert.equal(isEmoji(""), false);
});

test("icons round-trip through their stored form", () => {
  for (const value of ["🚀", "icon:rocket", "icon:rocket:blue", "file:abc", "emoji:def"]) {
    assert.equal(formatIcon(parseIcon(value)), value);
  }
  assert.deepEqual(parseIcon("info"), { kind: "icon", name: "light-bulb", color: null });
  assert.deepEqual(parseIcon("icon:rocket:plaid"), { kind: "icon", name: "rocket", color: null });
  assert.equal(parseIcon("hello"), null);
  assert.equal(parseIcon(null), null);
  assert.equal(parseIcon("file:"), null);
});

test("recent icons keep the newest first, once each", () => {
  assert.deepEqual(rememberIcon(["a", "b", "c"], "b"), ["b", "a", "c"]);
  assert.deepEqual(rememberIcon(["a", "b"], "c", 2), ["c", "a"]);
});
