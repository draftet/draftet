import assert from "node:assert/strict";
import test from "node:test";
import { BRIDGE_SOURCE, appDocument } from "./appBridge.mjs";
import { cageFrameDocument, themeCss } from "./htmlFrame.mjs";

test("themeCss maps primary buttons to monochrome text/surface and includes native primitives", () => {
  const tokens = {
    "--color-surface": "#191919",
    "--color-panel": "#202020",
    "--color-text": "#ffffff",
    "--color-text-secondary": "#d4d4d4",
    "--color-accent": "#6e9bff",
    "--color-accent-text": "#111111",
    "--color-green": "#4ade80",
    "--color-green-bg": "#14532d",
  };
  const css = themeCss((name) => tokens[name] ?? "", { mode: "dark" });
  assert.ok(css.includes("--color-scheme:dark;"));
  assert.ok(css.includes("--primary:#ffffff;"));
  assert.ok(css.includes("--primary-foreground:#191919;"));
  assert.ok(css.includes("--accent:#6e9bff;"));
  assert.ok(css.includes("--tone-green:#4ade80;"));
  assert.ok(css.includes("--shadow-sm:"));
  assert.ok(css.includes("--shadow-md:"));

  const doc = appDocument("<button data-variant='primary'>Save</button>", css);
  assert.ok(doc.includes('<style id="draftet-theme">'));
  assert.ok(doc.includes("[data-badge]"));
  assert.ok(doc.includes("[data-card]"));
  assert.ok(doc.includes("[data-tabs]"));
  assert.ok(doc.includes("window.onThemeChange"));
  assert.ok(doc.includes("scrollbar-color"));
});

test("appDocument injects the functions-only window.app bridge, user, props, and entry", () => {
  const html = appDocument("<h1>Hello</h1>", ":root{--background:#fff}", {
    user: {
      id: "u1",
      name: "Alice",
      canEdit: true,
      canManage: false,
      groups: [{ id: "g1", name: "Admins" }],
    },
    props: { projectId: "p1" },
    entry: "widget",
  });
  assert.ok(html.includes(BRIDGE_SOURCE));
  assert.ok(html.includes("window.app = Object.freeze"));
  assert.ok(html.includes("window.functions = Object.freeze"));
  assert.ok(!html.includes("window.tables"));
  assert.ok(html.includes('"canEdit":true'));
  assert.ok(html.includes('"canManage":false'));
  assert.ok(html.includes('"groups":[{"id":"g1","name":"Admins"}]'));
  assert.ok(html.includes('"projectId":"p1"'));
  assert.ok(html.includes('"entry":"widget"'));
  assert.ok(html.includes("<h1>Hello</h1>"));
});

test("appDocument escapes script-breaking characters in context JSON", () => {
  const html = appDocument("<p>ok</p>", "", {
    props: { note: "</script><script>alert(1)</script>" },
  });
  assert.ok(!html.includes("</script><script>alert(1)</script>"));
  assert.ok(html.includes("\\u003c/script>"));
});

test("appDocument and cageFrameDocument enforce img-src policy and expose action/file/user bridge helpers", () => {
  const defaultDoc = appDocument("<img src='x'/>", "");
  assert.ok(defaultDoc.includes("img-src data: blob:;"));
  assert.ok(!defaultDoc.includes("img-src https:"));
  assert.ok(defaultDoc.includes('call("fn:action"'));
  assert.ok(defaultDoc.includes('call("app:listUsers"'));
  assert.ok(defaultDoc.includes('call("app:resolveFile"'));
  assert.ok(defaultDoc.includes('call("app:uploadFile"'));

  const defaultCage = cageFrameDocument(defaultDoc);
  assert.ok(defaultCage.includes("img-src data: blob:;"));
  assert.ok(!defaultCage.includes("img-src https:"));

  const extDoc = appDocument("<img src='https://example.com/a.jpg'/>", "", { allowExternalImages: true });
  assert.ok(extDoc.includes("img-src https: data: blob:;"));
  const extCage = cageFrameDocument(extDoc, { allowExternalImages: true });
  assert.ok(extCage.includes("img-src https: data: blob:;"));
  assert.ok(extCage.includes("frame-src 'none'"));
});
