import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { createRequire } from "node:module";
import {
  createUndoManager,
  cursorOffset,
  encodeCursor,
  fromBase64,
  insertSpans,
  loadTextCrdt,
  openText,
  ownCounter,
  ownUpdateSince,
  putSpans,
  render,
  setPlainText,
  snapshot,
  toBase64,
  updateSince,
  version,
} from "./index.js";

const wasmPath = createRequire(import.meta.url).resolve("loro-crdt/web/loro_wasm_bg.wasm");
await loadTextCrdt(await readFile(wasmPath));

test("concurrent plain text edits merge", () => {
  const base = openText();
  setPlainText(base, "Hello");

  const a = openText(snapshot(base));
  const b = openText(snapshot(base));
  const baseVersion = version(a);
  setPlainText(a, "Hello world");
  setPlainText(b, "Oh Hello");

  a.import(updateSince(b, baseVersion));
  b.import(updateSince(a, baseVersion));

  assert.equal(render(a).text, "Oh Hello world");
  assert.deepEqual(render(a), render(b));
});

test("renders formatting and mentions like the server", () => {
  const doc = openText();
  const text = doc.getText("text");
  text.insert(0, "Hi \uFFFC!");
  text.mark({ start: 0, end: 2 }, "bold", true);
  text.mark({ start: 3, end: 4 }, "mention", { kind: "user", id: "u1", label: "@Ada" });
  text.mark({ start: 0, end: 1 }, "italic", true);
  text.unmark({ start: 0, end: 1 }, "italic");
  doc.commit();

  const { text: plain, spans } = render(doc);

  assert.equal(plain, "Hi @Ada!");
  assert.deepEqual(spans[0], { insert: "Hi", attributes: { bold: true } });
  assert.deepEqual(spans[1], { insert: " " });
  assert.deepEqual(spans[3], { insert: "!" });
});

test("bold expands while typing after it, links do not", () => {
  const doc = openText();
  const text = doc.getText("text");
  text.insert(0, "ab");
  text.mark({ start: 0, end: 1 }, "bold", true);
  text.mark({ start: 1, end: 2 }, "link", { href: "https://example.com" });
  text.insert(1, "B");
  text.insert(3, "L");

  assert.deepEqual(render(doc).spans, [
    { insert: "aB", attributes: { bold: true } },
    { insert: "b", attributes: { link: { href: "https://example.com" } } },
    { insert: "L" },
  ]);
});

test("base64 round trips large binaries", () => {
  const bytes = Uint8Array.from({ length: 100_000 }, (_, index) => index % 256);
  assert.deepEqual(fromBase64(toBase64(bytes)), bytes);
});

test("own updates leave out changes imported from others", () => {
  const server = openText();
  setPlainText(server, "Hello");
  const editor = openText(snapshot(server));
  let counter = ownCounter(editor);

  editor.getText("text").insert(5, "!");
  const other = openText(snapshot(server));
  other.getText("text").insert(0, ">");
  editor.import(snapshot(other));
  server.import(snapshot(other)); // others' changes reach the server on their own
  editor.getText("text").insert(0, "#");

  const own = ownUpdateSince(editor, counter)!;
  counter = own.counter;
  server.import(own.update);
  assert.equal(render(server).text, "#>Hello!");
  assert.equal(ownUpdateSince(editor, counter), null);
});

test("undo only reverts the document's own changes", () => {
  const editor = openText();
  const undo = createUndoManager(editor);
  editor.getText("text").insert(0, "mine");
  editor.commit();

  const other = openText(snapshot(editor));
  other.getText("text").insert(4, " theirs");
  editor.import(updateSince(other, version(editor)));

  undo.undo();
  assert.equal(render(editor).text, " theirs");
});

test("inserted spans keep exactly their own formatting", () => {
  const doc = openText();
  const text = doc.getText("text");
  text.insert(0, "ab");
  text.mark({ start: 0, end: 1 }, "bold", true);

  insertSpans(doc, 1, [{ insert: "plain" }, { insert: "it", attributes: { italic: true } }]);

  assert.deepEqual(render(doc).spans, [
    { insert: "a", attributes: { bold: true } },
    { insert: "plain" },
    { insert: "it", attributes: { italic: true } },
    { insert: "b" },
  ]);
});

test("put spans changes only what differs, so concurrent edits still merge", () => {
  const server = openText();
  setPlainText(server, "Hello world");
  const other = openText(snapshot(server));
  const before = version(other);

  // Someone else appends; meanwhile this side's text becomes the wanted spans.
  other.getText("text").insert(11, "!");
  const wanted = [{ insert: "Hello", attributes: { bold: true } }, { insert: " big world" }];
  putSpans(server, wanted);
  assert.deepEqual(render(server).spans, wanted);

  server.import(updateSince(other, before));
  assert.deepEqual(render(server).spans, [...wanted.slice(0, 1), { insert: " big world!" }]);
});

test("an undo group is undone as one step", () => {
  const doc = openText();
  const undo = createUndoManager(doc);
  undo.groupStart();
  doc.getText("text").insert(0, "a");
  doc.commit();
  doc.getText("text").insert(1, "b");
  doc.commit();
  undo.groupEnd();
  doc.getText("text").insert(2, "c");
  doc.commit();

  undo.undo();
  assert.equal(render(doc).text, "ab");
  undo.undo();
  assert.equal(render(doc).text, "");
});

test("cursors stay with their characters while others edit", () => {
  const mine = openText();
  setPlainText(mine, "Hello world");
  const theirs = openText(snapshot(mine));
  const cursor = encodeCursor(theirs, 6)!;

  mine.getText("text").insert(0, ">> ");
  mine.commit();
  theirs.import(snapshot(mine));

  assert.equal(cursorOffset(theirs, cursor), 9);
  assert.equal(cursorOffset(mine, cursor), 9);
  assert.equal(cursorOffset(openText(), cursor), null);
});

