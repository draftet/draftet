import assert from "node:assert/strict";
import test from "node:test";
import { resolveEmbedUrl } from "./embedUrl.mjs";
import { cageFrameDocument, frameDocument } from "./htmlFrame.mjs";

test("resolveEmbedUrl accepts https URLs and rejects unsafe schemes or credentials", () => {
  const generic = resolveEmbedUrl("https://example.com/demo?a=1");
  assert.equal(generic.embedUrl, "https://example.com/demo?a=1");
  assert.equal(generic.provider, "example.com");

  assert.ok(resolveEmbedUrl("http://example.com").error);
  assert.ok(resolveEmbedUrl("javascript:alert(1)").error);
  assert.ok(resolveEmbedUrl("data:text/html,<h1>x</h1>").error);
  assert.ok(resolveEmbedUrl("https://user:pass@example.com/").error);
  assert.ok(resolveEmbedUrl("").error);
});

test("resolveEmbedUrl rewrites YouTube, Vimeo, Loom, and Figma links to embed URLs", () => {
  const yt = resolveEmbedUrl("https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=1m30s");
  assert.equal(yt.embedUrl, "https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ?start=90");
  assert.equal(yt.provider, "YouTube");
  assert.equal(yt.isVideo, true);

  const ytShort = resolveEmbedUrl("https://youtu.be/dQw4w9WgXcQ");
  assert.equal(ytShort.embedUrl, "https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ");
  assert.equal(ytShort.isVideo, true);

  const vimeo = resolveEmbedUrl("https://vimeo.com/123456789");
  assert.equal(vimeo.embedUrl, "https://player.vimeo.com/video/123456789");
  assert.equal(vimeo.isVideo, true);

  const loom = resolveEmbedUrl("https://www.loom.com/share/abc123def456");
  assert.equal(loom.embedUrl, "https://www.loom.com/embed/abc123def456");
  assert.equal(loom.isVideo, true);

  const figma = resolveEmbedUrl("https://www.figma.com/design/abc123/My-File");
  assert.equal(
    figma.embedUrl,
    "https://www.figma.com/embed?embed_host=n&url=https%3A%2F%2Fwww.figma.com%2Fdesign%2Fabc123%2FMy-File",
  );
  assert.equal(figma.provider, "Figma");
  assert.equal(figma.isVideo, false);
});

test("cageFrameDocument wraps zero-network srcDoc inside a frame-src none outer cage", () => {
  const inner = frameDocument("<p>Hi \"there\"</p>", { theme: ":root{--color-scheme:dark;}" });
  const caged = cageFrameDocument(inner);
  assert.ok(caged.includes("frame-src 'none'"));
  assert.ok(caged.includes("img-src data: blob:"));
  assert.ok(caged.includes("html{color-scheme:dark}"));
  assert.ok(caged.includes("iframe{color-scheme:inherit}"));
  assert.ok(caged.includes('sandbox="allow-scripts allow-forms"'));
  assert.ok(caged.includes("&quot;there&quot;"));
});
