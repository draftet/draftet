import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import test from "node:test";

// Colors come from the theme: stylesheets use the tokens in `styles/tokens.css`, never color values.
const styles = new URL("./styles/", import.meta.url);
const sheets = readdirSync(styles).filter((name) => name.endsWith(".css"));
const read = (name) => readFileSync(new URL(name, styles), "utf8");
const tokens = read("tokens.css");
const defined = new Set([...tokens.matchAll(/^\s*(--color-[a-z0-9-]+):/gm)].map((match) => match[1]));

test("stylesheets have no color values outside the tokens", () => {
  for (const name of sheets.filter((sheet) => sheet !== "tokens.css")) {
    read(name).split("\n").forEach((line, index) => {
      const color = /#[0-9a-f]{3,8}\b|\b(?:rgba?|hsla?|lch|oklch)\(|:\s*(?:white|black)\s*;/i.exec(line);
      assert.equal(color, null, `${name}:${index + 1} uses a color value: ${line.trim()}`);
    });
  }
});

test("every color token used is defined", () => {
  for (const name of sheets) {
    for (const [, token] of read(name).matchAll(/var\((--color-[a-z0-9-]+)/g)) {
      assert.ok(defined.has(token), `${name} uses ${token}, which tokens.css doesn't define`);
    }
  }
});
