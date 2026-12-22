import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";

const TS_EXTS = new Set([".ts", ".tsx"]);

function collectTsFiles(entryPath) {
  if (!entryPath || !fs.existsSync(entryPath)) return [];
  const stat = fs.statSync(entryPath);
  if (stat.isFile()) {
    return TS_EXTS.has(path.extname(entryPath)) ? [entryPath] : [];
  }
  const files = [];
  for (const name of fs.readdirSync(entryPath).sort()) {
    const full = path.join(entryPath, name);
    const childStat = fs.statSync(full);
    if (childStat.isDirectory()) {
      files.push(...collectTsFiles(full));
    } else if (childStat.isFile() && TS_EXTS.has(path.extname(name)) && !name.endsWith(".d.ts")) {
      files.push(full);
    }
  }
  return files;
}

function loadTypeScript(rootDir) {
  const candidates = [
    path.join(rootDir, "package.json"),
    import.meta.url,
  ];
  for (const from of candidates) {
    try {
      const req = createRequire(from);
      return req("typescript");
    } catch {
      // try next resolution base
    }
  }
  return null;
}

function hasReactTypes(rootDir) {
  try {
    createRequire(path.join(rootDir, "package.json")).resolve("@types/react/package.json");
    return true;
  } catch {
    return false;
  }
}

/**
 * Type-checks the app's TypeScript files (`schema.ts`, `functions/`, and `ui/` when present)
 * against the generated `.draftet/*.d.ts` definitions before deploying.
 * Throws with formatted TypeScript diagnostics on error.
 */
export function typecheckFunctions(rootDir, functionsEntry, { schemaFile = null, uiDir = "ui" } = {}) {
  const resolvedEntry = functionsEntry ? path.resolve(rootDir, functionsEntry) : null;
  const tsFiles = resolvedEntry ? collectTsFiles(resolvedEntry) : [];
  if (schemaFile && TS_EXTS.has(path.extname(schemaFile)) && fs.existsSync(schemaFile)) {
    const resolvedSchema = path.resolve(schemaFile);
    if (!tsFiles.includes(resolvedSchema)) {
      tsFiles.push(resolvedSchema);
    }
  }

  let uiChecked = 0;
  if (uiDir) {
    const resolvedUi = path.resolve(rootDir, uiDir);
    const uiFiles = collectTsFiles(resolvedUi);
    const needsReact = uiFiles.some((f) => f.endsWith(".tsx"));
    if (uiFiles.length > 0 && (!needsReact || hasReactTypes(rootDir))) {
      for (const f of uiFiles) {
        if (!tsFiles.includes(f)) tsFiles.push(f);
      }
      uiChecked = uiFiles.length;
    }
  }

  if (tsFiles.length === 0) return { checked: 0, uiChecked: 0, skipped: true };

  const ts = loadTypeScript(rootDir);
  if (!ts) {
    throw new Error(
      "TypeScript compiler not found; install `typescript` to typecheck functions before deploy (or pass --no-typecheck)",
    );
  }

  const dtsFiles = [
    path.join(rootDir, ".draftet", "dataModel.d.ts"),
    path.join(rootDir, ".draftet", "api.d.ts"),
    path.join(rootDir, ".draftet", "schema.d.ts"),
    path.join(rootDir, ".draftet", "react.d.ts"),
  ].filter((p) => fs.existsSync(p));

  let compilerOptions = {
    target: ts.ScriptTarget.ES2022,
    module: ts.ModuleKind.ESNext,
    moduleResolution: ts.ModuleResolutionKind.Bundler,
    jsx: ts.JsxEmit.ReactJSX,
    noEmit: true,
    skipLibCheck: true,
    strict: true,
    esModuleInterop: true,
    allowJs: true,
    lib: ["lib.es2022.d.ts", "lib.dom.d.ts", "lib.dom.iterable.d.ts"],
  };

  const tsconfigPath = path.join(rootDir, "tsconfig.json");
  if (fs.existsSync(tsconfigPath)) {
    const read = ts.readConfigFile(tsconfigPath, ts.sys.readFile);
    if (!read.error && read.config?.compilerOptions) {
      const parsed = ts.convertCompilerOptionsFromJson(read.config.compilerOptions, rootDir);
      if (parsed.errors.length === 0) {
        compilerOptions = {
          ...compilerOptions,
          ...parsed.options,
          noEmit: true,
          skipLibCheck: true,
        };
      }
    }
  }

  const rootNames = [...dtsFiles, ...tsFiles];
  const program = ts.createProgram(rootNames, compilerOptions);
  const diagnostics = ts
    .getPreEmitDiagnostics(program)
    .filter((d) => d.category === ts.DiagnosticCategory.Error);

  if (diagnostics.length > 0) {
    const formatted = diagnostics.map((diag) => {
      const msg = ts.flattenDiagnosticMessageText(diag.messageText, "\n");
      if (diag.file && diag.start !== undefined) {
        const { line, character } = diag.file.getLineAndCharacterOfPosition(diag.start);
        const rel = path.relative(rootDir, diag.file.fileName);
        return `${rel}(${line + 1},${character + 1}): error TS${diag.code}: ${msg}`;
      }
      return `error TS${diag.code}: ${msg}`;
    });
    throw new Error(`TypeScript check failed against live schema:\n${formatted.join("\n")}`);
  }

  return { checked: tsFiles.length, uiChecked, skipped: false };
}
