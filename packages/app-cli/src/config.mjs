import fs from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import * as esbuild from "esbuild";
import { defineSchema, defineTable, externalTable, f } from "./schema.mjs";

const SCHEMA_HELPER_PATH = fileURLToPath(new URL("./schema.mjs", import.meta.url));
const UI_CODE_EXTS = new Set([".ts", ".tsx", ".js", ".jsx", ".mjs"]);
const UI_HTML_EXTS = new Set([".html", ".htm"]);

/**
 * Parses a `.env` / `.env.local` file into a key->value object.
 * Supports comments (`#`), blank lines, optional `export `, and single/double quoted values.
 */
export function parseEnvFile(text) {
  const out = {};
  for (const rawLine of text.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith("#")) continue;
    const cleaned = line.startsWith("export ") ? line.slice(7).trim() : line;
    const eq = cleaned.indexOf("=");
    if (eq <= 0) continue;
    const key = cleaned.slice(0, eq).trim();
    if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(key)) continue;
    let val = cleaned.slice(eq + 1).trim();
    if (
      (val.startsWith('"') && val.endsWith('"') && val.length >= 2) ||
      (val.startsWith("'") && val.endsWith("'") && val.length >= 2)
    ) {
      val = val.slice(1, -1);
    } else {
      const hashIdx = val.indexOf(" #");
      if (hashIdx >= 0) val = val.slice(0, hashIdx).trim();
    }
    out[key] = val;
  }
  return out;
}

/**
 * Loads `.env` and `.env.local` from `rootDir` (precedence: process.env > .env.local > .env).
 */
export function loadProjectEnv(rootDir) {
  const merged = {};
  for (const filename of [".env", ".env.local"]) {
    const full = path.join(rootDir, filename);
    if (fs.existsSync(full)) {
      Object.assign(merged, parseEnvFile(fs.readFileSync(full, "utf8")));
    }
  }
  return {
    get(key) {
      return process.env[key] !== undefined ? process.env[key] : merged[key];
    },
  };
}

/**
 * Locates the app's `schema.ts` / `schema.mjs` file by convention:
 *   1. Explicit `schemaPath` if provided in `draftet.config.json`
 *   2. `<rootDir>/schema.ts` or `schema.mjs`
 *   3. `<functionsDir>/schema.ts` or `schema.mjs` (Convex-style)
 */
export function findSchemaFile(rootDir, functionsPath = "functions", explicitSchemaPath = null) {
  if (explicitSchemaPath) {
    const resolved = path.resolve(rootDir, explicitSchemaPath);
    if (!fs.existsSync(resolved)) {
      throw new Error(`Schema file not found: ${explicitSchemaPath}`);
    }
    return resolved;
  }

  const candidates = [
    path.join(rootDir, "schema.ts"),
    path.join(rootDir, "schema.mjs"),
    ...(functionsPath
      ? [
          path.resolve(rootDir, functionsPath, "schema.ts"),
          path.resolve(rootDir, functionsPath, "schema.mjs"),
        ]
      : []),
  ];

  for (const candidate of candidates) {
    if (fs.existsSync(candidate) && fs.statSync(candidate).isFile()) {
      return candidate;
    }
  }
  return null;
}

/**
 * Compiles and evaluates a TypeScript/ESM `schema.ts` file using esbuild.
 * Resolves `@draftet/app/schema` automatically even when `draftet-app` is run via npx without local install.
 */
export async function loadSchemaFile(schemaFile) {
  const result = await esbuild.build({
    entryPoints: [schemaFile],
    bundle: true,
    write: false,
    format: "esm",
    platform: "node",
    target: "es2022",
    logLevel: "silent",
    plugins: [
      {
        name: "draftet-app-schema-resolve",
        setup(build) {
          build.onResolve({ filter: /^@draftet\/app\/schema$/ }, () => ({
            path: SCHEMA_HELPER_PATH,
          }));
        },
      },
    ],
  });

  const out = result.outputFiles[0];
  if (!out) throw new Error(`Failed to compile schema file: ${schemaFile}`);

  // Support both `import { defineSchema, ... } from "@draftet/app/schema"` and ambient globals.
  const prev = {
    defineSchema: globalThis.defineSchema,
    defineTable: globalThis.defineTable,
    externalTable: globalThis.externalTable,
    f: globalThis.f,
  };
  Object.assign(globalThis, { defineSchema, defineTable, externalTable, f });

  try {
    const dataUrl = `data:text/javascript;base64,${Buffer.from(out.text, "utf8").toString("base64")}`;
    const mod = await import(dataUrl);
    const exported = mod.default ?? mod.schema;
    if (!exported || exported.__kind !== "n_schema" || !Array.isArray(exported.tables)) {
      throw new Error(
        `${path.basename(schemaFile)} must default-export the result of defineSchema({ ... })`,
      );
    }
    return exported.tables;
  } finally {
    for (const [k, v] of Object.entries(prev)) {
      if (v === undefined) delete globalThis[k];
      else globalThis[k] = v;
    }
  }
}

/**
 * Auto-discovers UI entries inside `<rootDir>/ui/` when `ui` isn't explicitly set in `draftet.config.json`.
 * - Top-level `.html`/`.htm` files become entries by stem (`ui/main.html` -> `"main"`).
 * - Local scripts referenced via `<script src="./...">` from an HTML file are treated as assets
 *   of that HTML entry rather than separate UI entries.
 * - Remaining top-level `.ts`/`.tsx`/`.js`/`.jsx` files become standalone entries (`ui/widget.tsx` -> `"widget"`).
 */
export function discoverUiEntries(rootDir, uiDir = "ui") {
  const resolved = path.resolve(rootDir, uiDir);
  if (!fs.existsSync(resolved) || !fs.statSync(resolved).isDirectory()) {
    return {};
  }

  const entries = fs.readdirSync(resolved, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name));
  const htmlFiles = [];
  const codeFiles = [];

  for (const item of entries) {
    if (!item.isFile()) continue;
    if (item.name.startsWith(".") || item.name.startsWith("_")) continue;
    if (item.name.endsWith(".d.ts") || item.name.includes(".test.")) continue;
    const ext = path.extname(item.name).toLowerCase();
    if (UI_HTML_EXTS.has(ext)) htmlFiles.push(item.name);
    else if (UI_CODE_EXTS.has(ext)) codeFiles.push(item.name);
  }

  const result = {};
  const referencedScripts = new Set();

  for (const name of htmlFiles) {
    const full = path.join(resolved, name);
    const stem = name.slice(0, -path.extname(name).length);
    result[stem] = path.relative(rootDir, full).replace(/\\/g, "/");

    const html = fs.readFileSync(full, "utf8");
    const scriptRe = /<script\b[^>]*src=["']([^"']+)["'][^>]*>/gi;
    for (const m of html.matchAll(scriptRe)) {
      if (!/^(https?:|data:|\/\/)/i.test(m[1])) {
        referencedScripts.add(path.resolve(resolved, m[1]));
      }
    }
  }

  for (const name of codeFiles) {
    const full = path.join(resolved, name);
    if (referencedScripts.has(full)) continue;
    const stem = name.slice(0, -path.extname(name).length);
    if (stem in result) continue;
    result[stem] = path.relative(rootDir, full).replace(/\\/g, "/");
  }

  return result;
}

/**
 * Loads app configuration using Convex-style conventions:
 *   - `.env` / `.env.local` / `process.env` provide `DRAFTET_URL`, `DRAFTET_APP_ID`, `DRAFTET_DEPLOY_KEY`
 *   - `schema.ts` (or `functions/schema.ts`) defines owned & external tables via `defineSchema(...)`
 *   - `functions/` holds server functions
 *   - `ui/` (optional) holds embedded UI entries
 *   - `draftet.config.json` / `draftet.config.mjs` is completely optional for overrides or legacy configs
 */
export async function loadConfig(rootDir, { requireRemote = true, loadSchema = true } = {}) {
  const env = loadProjectEnv(rootDir);
  const jsonPath = path.join(rootDir, "draftet.config.json");
  const mjsPath = path.join(rootDir, "draftet.config.mjs");

  let raw = {};
  let configPath = null;
  if (fs.existsSync(jsonPath)) {
    configPath = jsonPath;
    raw = JSON.parse(fs.readFileSync(jsonPath, "utf8"));
  } else if (fs.existsSync(mjsPath)) {
    configPath = mjsPath;
    const mod = await import(`${pathToFileURL(mjsPath).href}?t=${Date.now()}`);
    raw = mod.default ?? mod;
  }

  if (!raw || typeof raw !== "object") {
    throw new Error(`${configPath} must export an object`);
  }

  const url = String(env.get("DRAFTET_URL") || raw.url || "").replace(/\/+$/, "");
  const webUrl = String(env.get("DRAFTET_WEB_URL") || raw.webUrl || url).replace(/\/+$/, "");
  const workspaceId = String(env.get("DRAFTET_WORKSPACE_ID") || raw.workspaceId || "").trim();
  const appId = String(env.get("DRAFTET_APP_ID") || raw.appId || "").trim();
  const deployKey = String(env.get("DRAFTET_DEPLOY_KEY") || "").trim();
  const serverKey = String(env.get("DRAFTET_SERVER_KEY") || "").trim();

  if (requireRemote && !url) {
    throw new Error("Missing server URL — set DRAFTET_URL in .env.local (or url in draftet.config.json)");
  }
  if (requireRemote && !appId) {
    throw new Error("Missing app ID — set DRAFTET_APP_ID in .env.local (or appId in draftet.config.json)");
  }

  const functions =
    raw.functions === false || raw.functions === null ? null : (raw.functions ?? "functions");
  const functionsExplicit = typeof raw.functions === "string" && raw.functions.trim() !== "";
  const clearFunctions = raw.functions === false || raw.functions === null;

  const explicitSchema = typeof raw.schema === "string" && raw.schema.trim() ? raw.schema.trim() : null;
  const schemaFile = findSchemaFile(rootDir, functions, explicitSchema);

  let tables;
  if (loadSchema) {
    if (schemaFile && Array.isArray(raw.tables)) {
      throw new Error(
        `Found both ${path.relative(rootDir, schemaFile)} and \`tables\` in ${path.basename(configPath)} — define tables in one place (prefer schema.ts).`,
      );
    } else if (schemaFile) {
      tables = await loadSchemaFile(schemaFile);
    } else if (Array.isArray(raw.tables)) {
      tables = raw.tables;
    }
  }

  const ui =
    raw.ui && typeof raw.ui === "object"
      ? raw.ui
      : raw.ui === false || raw.ui === null
        ? {}
        : discoverUiEntries(rootDir, typeof raw.ui === "string" ? raw.ui : "ui");

  return {
    configPath,
    schemaFile,
    rootDir,
    url,
    webUrl,
    workspaceId,
    appId,
    deployKey,
    serverKey,
    functions,
    functionsExplicit,
    clearFunctions,
    ui,
    tables,
  };
}
