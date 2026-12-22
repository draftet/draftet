import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { createRequire } from "node:module";
import test from "node:test";
import { AllSelection, EditorState, TextSelection } from "prosemirror-state";
import { loadTextCrdt, openText, render, snapshot, updateSince, version } from "text-crdt-js";
import { Fragment, Slice } from "prosemirror-model";
import { applyLoroDelta, applyTransactionToLoro, docFromSpans, safeHref, schema, sliceParagraphs } from "./richText.mjs";

const wasmPath = createRequire(import.meta.url).resolve("loro-crdt/web/loro_wasm_bg.wasm");
await loadTextCrdt(await readFile(wasmPath));

/** A client: a Loro document and the ProseMirror state bound to it. */
function client(state = null) {
  const doc = openText(state);
  const editor = {
    doc,
    state: EditorState.create({ schema, doc: docFromSpans(render(doc).spans) }),
    edit(change) {
      const tr = change(editor.state.tr);
      applyTransactionToLoro(doc.getText("text"), tr);
      doc.commit({ origin: "editor" });
      editor.state = editor.state.apply(tr);
    },
  };
  doc.subscribe((batch) => {
    if (batch.origin === "editor") return;
    for (const event of batch.events) {
      if (event.diff.type !== "text") continue;
      editor.state = editor.state.apply(applyLoroDelta(editor.state.tr, event.diff.diff));
    }
  });
  return editor;
}

function exchange(a, b) {
  const [fromA, fromB] = [version(b.doc), version(a.doc)];
  const toB = updateSince(a.doc, fromA);
  const toA = updateSince(b.doc, fromB);
  b.doc.import(toB);
  a.doc.import(toA);
}

function assertBound(editor) {
  assert.ok(editor.state.doc.eq(docFromSpans(render(editor.doc).spans)), "ProseMirror and Loro differ");
}

test("typing and formatting in ProseMirror keep the Loro text in step", () => {
  const editor = client();
  editor.edit((tr) => tr.insertText("Hello world", 1));
  editor.edit((tr) => tr.addMark(1, 6, schema.marks.bold.create()));
  editor.edit((tr) => tr.delete(6, 12).insertText("!", 6));

  assert.equal(render(editor.doc).text, "Hello!");
  // Bold is inclusive in ProseMirror and expands after in Loro: "!" typed after it is bold too.
  assert.deepEqual(render(editor.doc).spans, [{ insert: "Hello!", attributes: { bold: true } }]);
  assertBound(editor);
});

test("select-all edits replace the whole text", () => {
  for (const initial of ["", "Old title"]) {
    const editor = client();
    if (initial) editor.edit((tr) => tr.insertText(initial, 1));
    editor.edit((tr) => tr.setSelection(new AllSelection(tr.doc)).insertText("New"));
    editor.edit((tr) => tr.setSelection(new AllSelection(tr.doc)).addMark(0, tr.doc.content.size, schema.marks.bold.create()));

    assert.deepEqual(render(editor.doc).spans, [{ insert: "New", attributes: { bold: true } }]);
    assertBound(editor);
  }
});

test("typed text carries exactly the marks ProseMirror gives it", () => {
  const editor = client();
  editor.edit((tr) => tr.insertText("ab", 1));
  editor.edit((tr) => tr.addMark(1, 2, schema.marks.bold.create()).addMark(2, 3, schema.marks.link.create({ href: "https://x.dev" })));

  // ProseMirror continues bold after "a" (inclusive) and doesn't continue the link after "b".
  editor.edit((tr) => {
    tr.setSelection(TextSelection.create(tr.doc, 2));
    return tr.insertText("A", 2).insertText("B", 4);
  });
  editor.edit((tr) => tr.insertText("plain", 1, 1).removeMark(1, 6, schema.marks.bold));

  assertBound(editor);
});

test("remote edits update the other client's ProseMirror document", () => {
  const a = client();
  a.edit((tr) => tr.insertText("Shared text", 1));
  const b = client(snapshot(a.doc));

  a.edit((tr) => tr.addMark(1, 7, schema.marks.italic.create()));
  a.edit((tr) => tr.insertText(" more", 12));
  a.edit((tr) => tr.delete(1, 2));
  exchange(a, b);

  assert.ok(b.state.doc.eq(a.state.doc));
  assertBound(b);
});

test("concurrent edits on both sides converge", () => {
  const a = client();
  a.edit((tr) => tr.insertText("Hello world", 1));
  const b = client(snapshot(a.doc));

  a.edit((tr) => tr.insertText(" big", 6).addMark(1, 6, schema.marks.bold.create()));
  b.edit((tr) => tr.delete(7, 12).insertText("there", 7).addMark(7, 12, schema.marks.code.create()));
  exchange(a, b);

  assert.ok(a.state.doc.eq(b.state.doc));
  assert.equal(render(a.doc).text, render(b.doc).text);
  assertBound(a);
  assertBound(b);
});

test("mentions are one U+FFFC character with the mention data", () => {
  const a = client();
  const mention = schema.nodes.mention.create({ kind: "user", id: "u1", label: "@Ada" });
  a.edit((tr) => tr.insertText("Hi !", 1).insert(4, mention));
  const b = client(snapshot(a.doc));

  assert.equal(render(a.doc).text, "Hi @Ada!");
  assert.equal(a.doc.getText("text").toString(), "Hi \uFFFC!");
  assert.ok(b.state.doc.eq(a.state.doc));
});

test("only safe link targets are rendered", () => {
  assert.equal(safeHref("https://example.com"), "https://example.com");
  assert.equal(safeHref("mailto:a@b.c"), "mailto:a@b.c");
  assert.equal(safeHref("/p/123"), "/p/123");
  assert.equal(safeHref("javascript:alert(1)"), null);
  assert.equal(safeHref("//evil.example"), null);
});

test("pasted slices split into paragraphs of spans", () => {
  const bold = schema.marks.bold.create();
  const paragraph = (...content) => schema.node("paragraph", null, content);
  const slice = new Slice(
    Fragment.from([paragraph(schema.text("one "), schema.text("bold", [bold])), paragraph(), paragraph(schema.text("three"))]),
    1,
    1,
  );

  assert.deepEqual(sliceParagraphs(slice), [
    [{ insert: "one " }, { insert: "bold", attributes: { bold: true } }],
    [],
    [{ insert: "three" }],
  ]);
});

