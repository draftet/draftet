import assert from "node:assert/strict";
import test from "node:test";
import { contrastOf, generateTheme, hexToLch, presetFor, resolveTheme, TEXT_CONTRAST, THEME_PRESETS } from "./theme.mjs";

const parse = (value) => value.match(/[\d.]+/g).map(Number);

function assertLch(value, [l, c, h]) {
  const [actualL, actualC, actualH] = parse(value);
  assert.ok(Math.abs(actualL - l) < 0.01, `${value}: lightness ${l}`);
  assert.ok(Math.abs(actualC - c) < 0.01, `${value}: chroma ${c}`);
  if (h !== undefined) assert.ok(Math.abs(actualH - h) < 0.05, `${value}: hue ${h}`);
}

test("converts hex to LCH as CSS does", () => {
  const { l, c, h } = hexToLch("#141625");
  assert.ok(Math.abs(l - 7.614) < 0.01 && Math.abs(c - 11.1) < 0.01 && Math.abs(h - 283.83) < 0.05);
  assert.deepEqual(hexToLch("#ffffff").c, 0);
  assert.equal(hexToLch("red"), null);
});

test("dark themes match Linear's values", () => {
  // Measured in Linear with background #141625 (LCH 7.614 11.101 283.83), contrast 30.
  const { mode, vars } = generateTheme({ background: "#141625", accent: "#c7c1f6", contrast: 30 });
  assert.equal(mode, "dark");
  assertLch(vars["--theme-bg-secondary"], [9.614, 11.601, 283.83]);
  assertLch(vars["--theme-bg-quaternary"], [11.864, 11.601]);
  assertLch(vars["--theme-bg-sidebar"], [4.364, 11.101]);
  assertLch(vars["--theme-border-secondary"], [17.214, 12.301]);
  assertLch(vars["--theme-text-tertiary"], [63.046, 6.55]);
  assertLch(vars["--theme-text-quaternary"], [39.025, 6.55]);
});

test("contrast spreads the steps", () => {
  // Linear at contrast 100: border-tertiary L0 + 51.2, text-tertiary 100 - (100 - L0) * 0.3.
  const { vars } = generateTheme({ background: "#141625", accent: "#c7c1f6", contrast: 100 });
  assertLch(vars["--theme-border-tertiary"], [7.614 + 51.2, 11.101 + 5.12]);
  assertLch(vars["--theme-text-tertiary"], [100 - (100 - 7.614) * 0.3, 6.55]);
});

test("light themes step darker and use dark text", () => {
  // Linear at contrast 100: bg-secondary L0 - 8.708, border-secondary L0 - 40.32 (chroma clamped
  // to 0), text-tertiary L0 * 0.3 with chroma C0 / 2 + 1.
  const { l, c } = hexToLch("#eff0fa");
  const { mode, vars } = generateTheme({ background: "#eff0fa", accent: "#2563eb", contrast: 100 });
  assert.equal(mode, "light");
  assertLch(vars["--theme-bg-secondary"], [l - 5.5 * 19 / 12, c]);
  assertLch(vars["--theme-border-secondary"], [l - 9.45 * 64 / 15, 0]);
  assertLch(vars["--theme-text-tertiary"], [l * 0.3, c / 2 + 1]);
});

test("gray backgrounds stay gray", () => {
  for (const background of ["#ffffff", "#191919"]) {
    const { vars } = generateTheme({ background, accent: "#2563eb", contrast: 30 });
    for (const name of ["bg-secondary", "bg-tertiary", "border-primary", "text-secondary", "gray-bg"]) {
      assert.equal(parse(vars[`--theme-${name}`])[1], 0, `${background} ${name}`);
    }
  }
});

test("the user's theme wins over the workspace's, system follows the device", () => {
  const midnight = { kind: "custom", background: "#141625", accent: "#c7c1f6", contrast: 30 };
  assert.equal(resolveTheme(midnight, null, false).background, "#141625");
  assert.equal(resolveTheme(midnight, { kind: "system" }, false).background, "#ffffff");
  assert.equal(resolveTheme(null, null, true).background, "#191919");
  assert.equal(presetFor(midnight)?.id, "midnight");
  assert.equal(presetFor({ ...midnight, contrast: 31 }), null);
});

test("every preset is light or dark as its name says", () => {
  for (const preset of THEME_PRESETS) {
    const { mode } = generateTheme(preset);
    const expected = ["dark", "midnight", "forest", "ocean", "contrast-dark"].includes(preset.id) ? "dark" : "light";
    assert.equal(mode, expected, preset.id);
  }
});

test("text is readable on every background", () => {
  const lightness = (vars, name) => Number(vars[`--theme-${name}`].match(/[\d.]+/)[0]);
  const themes = [...THEME_PRESETS];
  for (let level = 0; level < 256; level += 1) {
    const background = `#${level.toString(16).padStart(2, "0").repeat(3)}`;
    for (const contrast of [0, 30, 100]) themes.push({ background, accent: background, contrast });
  }
  for (const accent of ["#ffee00", "#000080", "#00ff00"]) {
    themes.push({ background: "#ffffff", accent, contrast: 30 }, { background: "#191919", accent, contrast: 30 });
  }

  for (const theme of themes) {
    const { vars } = generateTheme(theme);
    const check = (text, surface) => {
      const contrast = contrastOf(lightness(vars, text), lightness(vars, surface));
      assert.ok(contrast >= TEXT_CONTRAST, `${JSON.stringify(theme)}: ${text} on ${surface} is ${contrast.toFixed(2)}`);
    };
    for (const text of ["text-primary", "text-secondary", "text-tertiary", "blue-text"]) {
      check(text, "bg-primary");
      check(text, "blue-bg");
    }
    check("accent-ink", "bg-primary");
    check("accent-text", "accent");
    assert.equal(lightness(vars, "blue-text"), Number(vars["--theme-tag-text-l"]));
    assert.equal(lightness(vars, "blue-bg"), Number(vars["--theme-tag-bg-l"]));
  }
});

test("a readable accent is used for text as it is", () => {
  const { vars } = generateTheme(THEME_PRESETS[0]);
  assert.equal(vars["--theme-accent-ink"], vars["--theme-accent"]);
});
