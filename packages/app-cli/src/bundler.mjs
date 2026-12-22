import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";
import * as esbuild from "esbuild";

const N_APP_BUILTIN_RESOLVE_PLUGIN = {
  name: "draftet-app-builtin-resolve",
  setup(build) {
    build.onResolve({ filter: /^@draftet\/app\/(react|client|schema)$/ }, (args) => {
      const sub = args.path.slice("@draftet/app/".length);
      return { path: fileURLToPath(new URL(`./${sub}.mjs`, import.meta.url)) };
    });
  },
};

const CODE_EXTS = new Set([".ts", ".tsx", ".js", ".jsx", ".mjs"]);

function escapeInlineScript(code) {
  return code.replace(/<\/script/gi, "<\\/script");
}

function escapeInlineStyle(css) {
  return css.replace(/<\/style/gi, "<\\/style");
}

const SCHEMA_FILES = new Set(["schema.ts", "schema.js", "schema.mjs"]);

function collectFunctionFiles(dir, isRoot = true) {
  const entries = fs.readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name));
  const files = [];
  for (const entry of entries) {
    if (entry.name.startsWith(".") || entry.name.startsWith("_")) continue;
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      files.push(...collectFunctionFiles(full, false));
    } else if (
      CODE_EXTS.has(path.extname(entry.name)) &&
      !entry.name.endsWith(".d.ts") &&
      !entry.name.includes(".test.") &&
      !(isRoot && SCHEMA_FILES.has(entry.name))
    ) {
      files.push(full);
    }
  }
  return files;
}

function modulePathForFile(baseDir, file) {
  const rel = path.relative(baseDir, file).replace(/\\/g, "/");
  const ext = path.extname(rel);
  const modPath = ext ? rel.slice(0, -ext.length) : rel;
  if (!modPath || modPath.includes(":")) {
    throw new Error(`Invalid function module path "${modPath}" (from ${rel})`);
  }
  return { rel, modPath };
}

function loadTypeScriptOptional(rootDir) {
  for (const from of [path.join(rootDir, "package.json"), import.meta.url]) {
    try {
      return createRequire(from)("typescript");
    } catch {
      // try next base
    }
  }
  return null;
}

const FUNCTION_HELPERS = {
  publicQuery: { kind: "query", visibility: "public" },
  appQuery: { kind: "query", visibility: "app" },
  internalQuery: { kind: "query", visibility: "internal" },
  publicMutation: { kind: "mutation", visibility: "public" },
  appMutation: { kind: "mutation", visibility: "app" },
  internalMutation: { kind: "mutation", visibility: "internal" },
  publicAction: { kind: "action", visibility: "public" },
  appAction: { kind: "action", visibility: "app" },
  internalAction: { kind: "action", visibility: "internal" },
};

function unwrapCallMeta(ts, node) {
  let cur = node;
  while (cur) {
    if (ts.isParenthesizedExpression(cur) || ts.isAsExpression(cur) || (ts.isSatisfiesExpression && ts.isSatisfiesExpression(cur))) {
      cur = cur.expression;
      continue;
    }
    break;
  }
  if (cur && ts.isCallExpression(cur) && ts.isIdentifier(cur.expression)) {
    return FUNCTION_HELPERS[cur.expression.text] ?? null;
  }
  return null;
}

function scanExportsInSource(source, filePath, ts) {
  const found = [];
  if (ts) {
    const sf = ts.createSourceFile(filePath, source, ts.ScriptTarget.ES2022, true);
    for (const stmt of sf.statements) {
      const modifiers = ts.canHaveModifiers(stmt) ? ts.getModifiers(stmt) : undefined;
      const isExported = Boolean(modifiers?.some((m) => m.kind === ts.SyntaxKind.ExportKeyword));
      if (isExported && ts.isVariableStatement(stmt)) {
        for (const decl of stmt.declarationList.declarations) {
          if (!ts.isIdentifier(decl.name) || !decl.initializer) continue;
          const meta = unwrapCallMeta(ts, decl.initializer);
          if (meta) found.push({ exportName: decl.name.text, ...meta });
        }
      } else if (ts.isExportAssignment(stmt) && !stmt.isExportEquals) {
        const meta = unwrapCallMeta(ts, stmt.expression);
        if (meta) found.push({ exportName: "default", ...meta });
      }
    }
    return found;
  }

  // Fallback scanner when `typescript` is not installed.
  const helperPat = Object.keys(FUNCTION_HELPERS).join("|");
  const namedRe = new RegExp(`\\bexport\\s+(?:const|let|var)\\s+([A-Za-z_$][\\w$]*)\\s*=\\s*(${helperPat})\\s*\\(`, "g");
  for (const m of source.matchAll(namedRe)) {
    found.push({ exportName: m[1], ...FUNCTION_HELPERS[m[2]] });
  }
  const defaultRe = new RegExp(`\\bexport\\s+default\\s+(${helperPat})\\s*\\(`, "g");
  for (const m of source.matchAll(defaultRe)) {
    found.push({ exportName: "default", ...FUNCTION_HELPERS[m[1]] });
  }
  return found;
}

/**
 * Statically scans local function source files for exported visibility-scoped
 * function definitions (`publicQuery`, `appQuery`, `internalQuery`, `publicMutation`,
 * `appMutation`, `internalMutation`) so `.draftet/api.d.ts` and `.draftet/api.js` include newly
 * added functions before deploy. Returns `null` when `functionsPath` is absent.
 */
export function discoverLocalFunctions(rootDir, functionsPath) {
  if (!functionsPath) return null;
  const resolved = path.resolve(rootDir, functionsPath);
  if (!fs.existsSync(resolved)) return null;

  const ts = loadTypeScriptOptional(rootDir);
  const stat = fs.statSync(resolved);
  const results = [];

  if (stat.isDirectory()) {
    const files = collectFunctionFiles(resolved);
    for (const file of files) {
      const { modPath } = modulePathForFile(resolved, file);
      const source = fs.readFileSync(file, "utf8");
      for (const { exportName, kind, visibility } of scanExportsInSource(source, file, ts)) {
        results.push({ name: `${modPath}:${exportName}`, kind, visibility });
      }
    }
  } else {
    const source = fs.readFileSync(resolved, "utf8");
    for (const { exportName, kind, visibility } of scanExportsInSource(source, resolved, ts)) {
      results.push({ name: exportName, kind, visibility });
    }
  }

  return results.sort((a, b) => a.name.localeCompare(b.name));
}

/**
 * Bundles `functions/` (directory or single file) into one ES module string for V8 (`function-runner`).
 * Directory bundles namespace every file by its relative path without extension
 * (e.g. `functions/tasks.ts` exporting `list` -> `"tasks:list"`), preventing export name
 * collisions across files and letting helper files coexist cleanly.
 * Returns `undefined` when the default path does not exist, and throws if an explicitly configured
 * path is missing so typos never silently wipe deployed functions.
 */
export async function bundleFunctions(rootDir, functionsPath, { required = false } = {}) {
  if (!functionsPath) return undefined;
  const resolved = path.resolve(rootDir, functionsPath);
  if (!fs.existsSync(resolved)) {
    if (required) {
      throw new Error(`Functions path not found: ${functionsPath}`);
    }
    return undefined;
  }

  const stat = fs.statSync(resolved);
  let buildOptions;
  if (stat.isDirectory()) {
    const files = collectFunctionFiles(resolved);
    if (files.length === 0) {
      if (required) {
        throw new Error(`No function source files found in: ${functionsPath}`);
      }
      return undefined;
    }
    const seen = new Map();
    const entries = files.map((file) => {
      const info = modulePathForFile(resolved, file);
      if (seen.has(info.modPath)) {
        throw new Error(
          `Duplicate function module path "${info.modPath}" (${seen.get(info.modPath)} and ${info.rel})`,
        );
      }
      seen.set(info.modPath, info.rel);
      return info;
    });

    const imports = entries.map((entry, idx) => `import * as __m${idx} from ${JSON.stringify("./" + entry.rel)};`);
    const props = entries.map((entry, idx) => `  ${JSON.stringify(entry.modPath)}: __m${idx},`);
    const contents = [...imports, "export const __modules = {", ...props, "};"].join("\n");
    buildOptions = {
      stdin: { contents, resolveDir: resolved, loader: "ts", sourcefile: "__n_functions_entry.ts" },
    };
  } else {
    buildOptions = { entryPoints: [resolved] };
  }

  const result = await esbuild.build({
    ...buildOptions,
    bundle: true,
    write: false,
    format: "esm",
    platform: "neutral",
    target: "es2022",
    mainFields: ["module", "main"],
    plugins: [N_APP_BUILTIN_RESOLVE_PLUGIN],
    logLevel: "silent",
  });

  const out = result.outputFiles.find((file) => file.path.endsWith(".js")) ?? result.outputFiles[0];
  return out ? out.text : "";
}

async function bundleScriptToIife(entryFile, rootDir) {
  const result = await esbuild.build({
    entryPoints: [entryFile],
    bundle: true,
    minify: true,
    treeShaking: true,
    define: {
      "process.env.NODE_ENV": '"production"',
    },
    write: false,
    outdir: path.join(rootDir, ".n-out"),
    format: "iife",
    platform: "browser",
    target: "es2022",
    jsx: "automatic",
    plugins: [N_APP_BUILTIN_RESOLVE_PLUGIN],
    logLevel: "silent",
  });
  let js = "";
  let css = "";
  for (const file of result.outputFiles) {
    if (file.path.endsWith(".css")) css += file.text + "\n";
    else if (file.path.endsWith(".js")) js += file.text + "\n";
  }
  return { js: js.trim(), css: css.trim() };
}

/**
 * Bundles one UI entry (`.html` with local `<script src>` / `<link rel="stylesheet">` OR a
 * `.ts`/`.tsx`/`.js`/`.jsx` entrypoint) into a single self-contained HTML string suitable for
 * the zero-network `default-src 'none'` iframe sandbox.
 */
export async function bundleUiEntry(rootDir, entryPath) {
  const resolved = path.resolve(rootDir, entryPath);
  if (!fs.existsSync(resolved)) {
    throw new Error(`UI entry not found: ${entryPath}`);
  }
  const ext = path.extname(resolved).toLowerCase();
  if (ext === ".html" || ext === ".htm") {
    let html = fs.readFileSync(resolved, "utf8");
    const entryDir = path.dirname(resolved);

    // Inline local stylesheets: <link rel="stylesheet" href="./styles.css">
    const linkRe = /<link\b[^>]*rel=["']stylesheet["'][^>]*href=["']([^"']+)["'][^>]*\/?>/gi;
    html = html.replace(linkRe, (match, href) => {
      if (/^(https?:|data:|\/\/)/i.test(href)) return match;
      const cssFile = path.resolve(entryDir, href);
      if (!fs.existsSync(cssFile)) throw new Error(`Stylesheet not found: ${href}`);
      const css = fs.readFileSync(cssFile, "utf8");
      return `<style>${escapeInlineStyle(css)}</style>`;
    });

    // Inline and bundle local scripts: <script ... src="./app.tsx"></script>
    const scriptRe = /<script\b[^>]*src=["']([^"']+)["'][^>]*>\s*<\/script>/gi;
    const matches = [...html.matchAll(scriptRe)];
    for (const m of matches) {
      const [full, src] = m;
      if (/^(https?:|data:|\/\/)/i.test(src)) continue;
      const scriptFile = path.resolve(entryDir, src);
      const { js, css } = await bundleScriptToIife(scriptFile, rootDir);
      const replacement = `${css ? `<style>${escapeInlineStyle(css)}</style>` : ""}<script>${escapeInlineScript(js)}</script>`;
      html = html.replace(full, () => replacement);
    }

    return html;
  }

  if (CODE_EXTS.has(ext)) {
    const { js, css } = await bundleScriptToIife(resolved, rootDir);
    return [
      "<div id=\"root\"></div>",
      css ? `<style>${escapeInlineStyle(css)}</style>` : "",
      `<script>${escapeInlineScript(js)}</script>`,
    ]
      .filter(Boolean)
      .join("\n");
  }

  throw new Error(`Unsupported UI entry extension: ${ext} (${entryPath})`);
}

/**
 * Bundles every configured named UI entry `{ [entryName]: filePath }` into `{ [entryName]: html }`.
 */
export async function bundleUiEntries(rootDir, uiConfig) {
  const ui = {};
  for (const [name, entryPath] of Object.entries(uiConfig ?? {})) {
    ui[name] = await bundleUiEntry(rootDir, entryPath);
  }
  return ui;
}
