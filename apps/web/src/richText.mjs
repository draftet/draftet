// ProseMirror <-> Loro binding for block text. A block's ProseMirror document is one paragraph whose
// positions map 1:1 to the Loro text's UTF-16 offsets: paragraph content starts at position 1, text
// counts its UTF-16 length, and a mention is an atom of size 1 stored as U+FFFC with a `mention` mark.
import { DOMParser, Mark, Schema } from "prosemirror-model";
import { AddMarkStep, RemoveMarkStep } from "prosemirror-transform";
import { colorDomAttributes, colorOfElement } from "./colors.mjs";

const OBJECT_REPLACEMENT = "\uFFFC";

/** A pasted element's color, only if it's one the backend takes. */
const colorAttrs = (dom) => {
  const color = colorOfElement(dom);
  return color ? { color } : false;
};

/** Marks are the formatting styles of `text-crdt-js`; their names are the Loro mark keys. */
export const schema = new Schema({
  nodes: {
    doc: { content: "paragraph" },
    paragraph: { content: "inline*", parseDOM: [{ tag: "p" }], toDOM: () => ["p", 0] },
    text: { group: "inline" },
    mention: {
      group: "inline",
      inline: true,
      atom: true,
      attrs: { kind: {}, id: {}, label: {} },
      toDOM: (node) => ["span", { class: "rich-mention", "data-kind": node.attrs.kind, "data-id": node.attrs.id }, node.attrs.label],
      parseDOM: [{
        tag: "span.rich-mention",
        getAttrs: (dom) => ({ kind: dom.dataset.kind, id: dom.dataset.id, label: dom.textContent }),
      }],
    },
  },
  marks: {
    link: {
      attrs: { href: {} },
      inclusive: false,
      toDOM: (mark) => ["a", { href: safeHref(mark.attrs.href), rel: "noopener noreferrer", target: "_blank" }, 0],
      parseDOM: [{ tag: "a[href]", getAttrs: (dom) => (safeHref(dom.getAttribute("href")) ? { href: dom.getAttribute("href") } : false) }],
    },
    bold: { toDOM: () => ["strong", 0], parseDOM: [{ tag: "strong" }, { tag: "b" }] },
    italic: { toDOM: () => ["em", 0], parseDOM: [{ tag: "em" }, { tag: "i" }] },
    underline: { toDOM: () => ["u", 0], parseDOM: [{ tag: "u" }] },
    strike: { toDOM: () => ["s", 0], parseDOM: [{ tag: "s" }, { tag: "del" }] },
    code: { inclusive: false, toDOM: () => ["code", 0], parseDOM: [{ tag: "code" }] },
    color: {
      attrs: { color: {} },
      toDOM: (mark) => ["span", { class: "rich-color", ...colorDomAttributes(mark.attrs.color) }, 0],
      parseDOM: [{ tag: "span.rich-color", getAttrs: colorAttrs }],
    },
    highlight: {
      attrs: { color: {} },
      toDOM: (mark) => ["mark", colorDomAttributes(mark.attrs.color), 0],
      parseDOM: [{ tag: "mark", getAttrs: (dom) => colorAttrs(dom) || { color: "yellow" } }],
    },
    comment: {
      attrs: { id: {} },
      inclusive: false,
      toDOM: (mark) => ["span", { class: "rich-comment", "data-comment": mark.attrs.id }, 0],
    },
  },
});

/**
 * Reads typed text and pastes from this editor with their line breaks, which ProseMirror would
 * otherwise turn into spaces. Pasted web pages still collapse whitespace, as they do when shown.
 */
class LineBreakParser extends DOMParser {
  parse(dom, options = {}) {
    return super.parse(dom, { ...options, preserveWhitespace: "full" });
  }

  parseSlice(dom, options = {}) {
    return super.parseSlice(dom, { ...options, preserveWhitespace: options.preserveWhitespace ? "full" : false });
  }
}

export const domParser = new LineBreakParser(schema, DOMParser.fromSchema(schema).rules);

const STYLE_KEYS = [...Object.keys(schema.marks), "mention"];

/** Only links to web pages, mail and the app itself are rendered; anything else (`javascript:`) is dropped. */
export function safeHref(href) {
  if (typeof href !== "string") return null;
  return /^(https?:\/\/|mailto:|\/(?!\/))/i.test(href.trim()) ? href.trim() : null;
}

/** The Loro mark value a ProseMirror mark stores. */
export function markValue(mark) {
  switch (mark.type.name) {
    case "color":
    case "highlight":
      return mark.attrs.color;
    case "link":
      return { href: mark.attrs.href };
    case "comment":
      return { id: mark.attrs.id };
    default:
      return true;
  }
}

function markFor(key, value) {
  const type = schema.marks[key];
  if (!type || value === null || value === undefined) return null;
  switch (key) {
    case "color":
    case "highlight":
      return type.create({ color: value });
    case "link":
      return type.create({ href: value.href });
    case "comment":
      return type.create({ id: value.id });
    default:
      return type.create();
  }
}

/** ProseMirror inline nodes for a run of Loro text with its attributes. */
export function inlineNodes(insert, attributes) {
  if (!insert) return [];
  const marks = Mark.setFrom(Object.entries(attributes ?? {}).map(([key, value]) => markFor(key, value)).filter(Boolean));
  const mention = attributes?.mention;
  if (mention) return Array.from(insert, () => schema.nodes.mention.create(mention, null, marks));
  return [schema.text(insert, marks)];
}

/** The ProseMirror document for a block's text spans. */
export function docFromSpans(spans) {
  const content = spans.flatMap((span) => inlineNodes(span.insert, span.attributes));
  return schema.node("doc", null, [schema.node("paragraph", null, content)]);
}

/** Loro attributes of an inline node: its marks, plus the mention data of a mention. */
function nodeAttributes(node) {
  const attributes = Object.fromEntries(node.marks.map((mark) => [mark.type.name, markValue(mark)]));
  if (node.type.name === "mention") attributes.mention = { kind: node.attrs.kind, id: node.attrs.id, label: node.attrs.label };
  return attributes;
}

/**
 * Applies a ProseMirror transaction to the Loro text, step by step, so the Loro text matches
 * `tr.doc` afterwards. The caller commits.
 */
export function applyTransactionToLoro(text, tr) {
  tr.steps.forEach((step, index) => {
    const before = tr.docs[index];
    const after = index + 1 < tr.docs.length ? tr.docs[index + 1] : tr.doc;

    if (step instanceof AddMarkStep || step instanceof RemoveMarkStep) {
      const range = { start: textIndex(before, step.from), end: textIndex(before, step.to) };
      if (range.end <= range.start) return;
      if (step instanceof AddMarkStep) text.mark(range, step.mark.type.name, markValue(step.mark));
      else text.unmark(range, step.mark.type.name);
    } else {
      step.getMap().forEach((oldStart, oldEnd, newStart, newEnd) => {
        const start = textIndex(before, oldStart);
        const end = textIndex(before, oldEnd);
        if (end > start) text.delete(start, end - start);
        if (newEnd > newStart) insertRange(text, after, newStart, newEnd);
      });
    }
  });
}

// The text index of a document position; positions outside the paragraph (a select-all) clamp to its ends.
function textIndex(doc, position) {
  return Math.min(Math.max(position - 1, 0), doc.content.size - 2);
}

function insertRange(text, doc, from, to) {
  let index = textIndex(doc, from);
  doc.nodesBetween(from, to, (node, pos) => {
    if (!node.isInline) return true;

    const start = Math.max(pos, from);
    const end = Math.min(pos + node.nodeSize, to);
    const content = node.isText ? node.text.slice(start - pos, end - pos) : OBJECT_REPLACEMENT;
    text.insert(index, content);
    setAttributes(text, index, index + content.length, nodeAttributes(node));
    index += content.length;
    return false;
  });
}

// Inserted text picks up neighbouring marks by their `expand` rule; make it carry exactly `wanted`.
function setAttributes(text, start, end, wanted) {
  let position = start;
  for (const segment of text.sliceDelta(start, end)) {
    const length = segment.insert.length;
    for (const key of STYLE_KEYS) {
      const want = wanted[key] ?? null;
      const have = segment.attributes?.[key] ?? null;
      if (JSON.stringify(want) === JSON.stringify(have)) continue;
      const range = { start: position, end: position + length };
      if (want === null) text.unmark(range, key);
      else text.mark(range, key, want);
    }
    position += length;
  }
}

/**
 * The paragraphs of a pasted slice as text spans, one array per paragraph. Loose inline content at
 * the start or end counts as its own paragraph.
 */
export function sliceParagraphs(slice) {
  const paragraphs = [];
  let inline = [];
  const flush = () => {
    if (inline.length > 0) paragraphs.push(inlineSpans(inline));
    inline = [];
  };
  slice.content.forEach((node) => {
    if (node.isInline) {
      inline.push(node);
      return;
    }
    flush();
    node.descendants((child) => {
      if (!child.isTextblock) return true;
      paragraphs.push(inlineSpans(child.children));
      return false;
    });
    if (node.isTextblock) paragraphs.push(inlineSpans(node.children));
  });
  flush();
  return paragraphs;
}

function inlineSpans(nodes) {
  return nodes.map((node) => {
    const attributes = nodeAttributes(node);
    const insert = node.isText ? node.text : OBJECT_REPLACEMENT;
    return Object.keys(attributes).length > 0 ? { insert, attributes } : { insert };
  });
}

/** Adds a Loro text delta (from an import or undo event) to a ProseMirror transaction. */
export function applyLoroDelta(tr, delta) {
  let pos = 1;
  for (const op of delta) {
    if (op.retain !== undefined) {
      for (const [key, value] of Object.entries(op.attributes ?? {})) {
        const type = schema.marks[key];
        if (!type) continue;
        tr.removeMark(pos, pos + op.retain, type);
        const mark = markFor(key, value);
        if (mark) tr.addMark(pos, pos + op.retain, mark);
      }
      pos += op.retain;
    } else if (op.insert !== undefined) {
      tr.insert(pos, inlineNodes(op.insert, op.attributes));
      pos += op.insert.length;
    } else if (op.delete !== undefined) {
      tr.delete(pos, pos + op.delete);
    }
  }
  return tr;
}
