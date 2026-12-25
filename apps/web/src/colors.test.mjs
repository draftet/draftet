import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { COLOR_NAMES, colorAttributes, colorDomAttributes, nearestColorName, normalizeHex, parseColor } from "./colors.mjs";
import { formatIcon, parseIcon } from "./pageIcon.mjs";
import { markValue, schema } from "./richText.mjs";

const ID = "0190f3c2-6b1e-7c44-9a53-2f1d0c5b7e88";

test("reads names, custom and workspace colors, nothing else", () => {
  assert.deepEqual(parseColor("blue"), { kind: "named", name: "blue" });
  assert.deepEqual(parseColor("#e11d48"), { kind: "custom", hex: "#e11d48" });
  assert.deepEqual(parseColor(`ws:${ID}`), { kind: "workspace", id: ID });
  for (const value of ["neon", "", null, undefined, 7, "#E11D48", "#e11", "#e11d48;", "ws:brand", `ws:${ID}"`, "constructor"]) {
    assert.equal(parseColor(value), null, String(value));
  }
});

test("typed colors become #rrggbb", () => {
  assert.equal(normalizeHex(" E11D48 "), "#e11d48");
  assert.equal(normalizeHex("#e14"), "#ee1144");
  assert.equal(normalizeHex("red"), null);
});

test("elements refer to their color", () => {
  assert.deepEqual(colorAttributes(null), {});
  assert.deepEqual(colorAttributes("blue"), { "data-color": "blue" });
  assert.deepEqual(colorAttributes("neon"), { "data-color": "gray" });
  assert.deepEqual(colorAttributes("#e11d48").style, { "--pick": "#e11d48" });
  // A workspace color this workspace doesn't have is gray.
  assert.equal(colorDomAttributes(`ws:${ID}`).style, `--pick: var(--ws-${ID}, #808080)`);
});

test("icons keep custom and workspace colors", () => {
  for (const color of [null, "blue", "#e11d48", `ws:${ID}`]) {
    const icon = { kind: "icon", name: "rocket", color };
    assert.deepEqual(parseIcon(formatIcon(icon)), icon);
  }
  assert.equal(parseIcon("icon:rocket:neon").color, null);
  assert.equal(parseIcon("icon:"), null);
});

test("copied text keeps its color, unknown ones are dropped", () => {
  const element = (dataset) => ({ dataset });
  const [colorRule] = schema.marks.color.spec.parseDOM;
  const [highlightRule] = schema.marks.highlight.spec.parseDOM;
  const mark = schema.marks.color.create({ color: "#e11d48" });
  const [, attributes] = schema.marks.color.spec.toDOM(mark);
  assert.equal(markValue(mark), "#e11d48");
  assert.deepEqual(colorRule.getAttrs(element({ color: attributes["data-color"], pick: attributes["data-pick"] })), { color: "#e11d48" });
  assert.equal(colorRule.getAttrs(element({ color: "neon" })), false);
  assert.deepEqual(highlightRule.getAttrs(element({})), { color: "yellow" });
});

test("the closest built-in color stands in where only those are known", () => {
  const expected = { "#e11d48": "red", "#2563eb": "blue", "#16a34a": "green", "#facc15": "yellow", "#f97316": "orange", "#9333ea": "purple", "#ec4899": "pink", "#7c4a2d": "brown", "#777777": "gray", "#000000": "gray" };
  for (const [hex, name] of Object.entries(expected)) assert.equal(nearestColorName(hex), name, hex);
});

test("every group of color styles covers all built-in colors and custom ones", () => {
  const css = readFileSync(new URL("./styles/components.css", import.meta.url), "utf8");
  const groups = new Map();
  for (const [, selector, name] of css.matchAll(/^([^\n{]*?)\[data-color="(\w+)"\]/gm)) {
    groups.set(selector, (groups.get(selector) ?? new Set()).add(name));
  }
  assert.ok(groups.size > 8);
  for (const [selector, names] of groups) {
    for (const name of [...COLOR_NAMES, "custom"]) {
      // Gray is what several show without a color.
      if (name !== "gray") assert.ok(names.has(name), `${selector} has no ${name}`);
    }
  }
});
