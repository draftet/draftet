import fs from "node:fs";
import path from "node:path";

function tsStringUnion(values) {
  if (!values || values.length === 0) return "string";
  return values.map((v) => JSON.stringify(v)).join(" | ");
}

function fieldTsType(field, validAliases = null) {
  switch (field.type) {
    case "title":
    case "text":
    case "unique_id":
      return "string";
    case "created_time":
    case "last_edited_time":
    case "datetime":
    case "number":
      return "number";
    case "boolean":
      return "boolean";
    case "select":
    case "status":
      return tsStringUnion((field.options ?? []).map((o) => o.name));
    case "multi_select":
      return `Array<${tsStringUnion((field.options ?? []).map((o) => o.name))}>`;
    case "relation": {
      const targetAlias = field.config?.targetTableAlias;
      if (typeof targetAlias === "string" && validAliases?.has(targetAlias)) {
        return `Id<${JSON.stringify(targetAlias)}>[]`;
      }
      return "string[]";
    }
    case "person":
    case "file":
      return "string[]";
    case "created_by":
    case "last_edited_by":
      return "string";
    default:
      return "unknown";
  }
}

/**
 * Merges a freshly fetched remote schema (authoritative for all external tables, whether
 * UI-owned or owned by another app) with local `owned: true` declarations in `draftet.config.json`.
 *
 * Returns:
 *   - `mergedSchema`: schema object ready for `writeCodegen` & pre-deploy TypeScript checking
 *   - `deployTables`: normalized `tables` array for `POST /deploy`, with `schemaHash` attached
 *     to every external table so the server rejects if an external table drifted mid-deploy.
 */
export function prepareTablesForDeploy(remoteSchema, configTables) {
  if (!Array.isArray(configTables)) {
    return {
      mergedSchema: remoteSchema,
      deployTables: undefined,
    };
  }

  const remoteById = new Map();
  for (const t of remoteSchema.tables ?? []) {
    if (t.tableId) remoteById.set(t.tableId, t);
  }
  for (const [id, t] of Object.entries(remoteSchema.extraTables ?? {})) {
    if (t) remoteById.set(id, t);
  }

  const mergedTables = [];
  const deployTables = [];

  for (const decl of configTables) {
    const alias = typeof decl?.alias === "string" ? decl.alias.trim() : "";
    if (!alias) {
      throw new Error("Each table entry in draftet.config.json requires a non-empty `alias`");
    }

    if (typeof decl.tableId === "string" && decl.tableId.trim() !== "") {
      const tableId = decl.tableId.trim();
      const hasFields = Array.isArray(decl.fields) && decl.fields.length > 0;
      const hasIndexes = decl.indexes && typeof decl.indexes === "object" && Object.keys(decl.indexes).length > 0;
      const hasPagesEnabled = decl.pagesEnabled !== undefined && decl.pagesEnabled !== null;
      if (hasFields || hasIndexes || hasPagesEnabled) {
        throw new Error(
          `External table "${alias}" is schema-read-only; remove \`fields\`, \`indexes\`, and \`pagesEnabled\` from draftet.config.json (they must be managed by the table's owner)`,
        );
      }

      const remote = remoteById.get(tableId);
      if (!remote || !remote.schemaHash || remote.hasReadAccess === false) {
        const appLabel = remoteSchema.name ? `"${remoteSchema.name}"` : "this app";
        throw new Error(
          `External table "${alias}" (${tableId}) has not been shared with ${appLabel}. Share the table with the app (in the table's Share menu or on the app's Tables tab), then re-run.`,
        );
      }

      mergedTables.push({
        ...remote,
        alias,
        owned: false,
        hasReadAccess: remote.hasReadAccess !== false,
        hasWriteAccess: remote.hasWriteAccess !== false,
        // External consumers may only target indexes that are already built.
        indexes: (remote.indexes ?? []).filter((idx) => !idx.building),
      });

      deployTables.push({
        alias,
        tableId,
        schemaHash: remote.schemaHash,
      });
    } else if (decl.owned === true) {
      if (decl.pagesEnabled !== undefined && decl.pagesEnabled !== null && typeof decl.pagesEnabled !== "boolean") {
        throw new Error(`Owned table "${alias}" \`pagesEnabled\` must be a boolean`);
      }

      const fields = [
        { id: "__title", name: "Name", type: "title", options: [] },
        ...(decl.fields ?? [])
          .filter((f) => f && typeof f.name === "string" && f.name && f.type !== "title")
          .map((f, idx) => ({
            id: `__f_${idx}`,
            name: f.name,
            type: f.type,
            ...(f.config !== undefined ? { config: f.config } : {}),
            options: (f.options ?? [])
              .map((opt, optIdx) =>
                typeof opt === "string"
                  ? { id: `__o_${optIdx}`, name: opt, color: "gray" }
                  : opt && typeof opt.name === "string"
                    ? { id: `__o_${optIdx}`, name: opt.name, color: opt.color ?? "gray" }
                    : null,
              )
              .filter(Boolean),
          })),
      ];

      // Staged indexes (`{ fields: [...], staged: true }`) backfill in the background and
      // are intentionally excluded from TypeScript index types until `staged: true` is removed.
      const indexes = Object.entries(decl.indexes ?? {})
        .filter(([, def]) => !(def && !Array.isArray(def) && def.staged === true))
        .map(([name, def], idx) => {
          const cols = Array.isArray(def) ? def : Array.isArray(def?.fields) ? def.fields : [];
          return {
            id: `__i_${idx}`,
            name,
            building: false,
            fields: cols.map((col) => {
              if (typeof col === "string") {
                return { fieldId: col, fieldName: col, direction: "asc" };
              }
              return {
                fieldId: col.field,
                fieldName: col.field,
                direction: col.direction === "desc" ? "desc" : "asc",
              };
            }),
          };
        });

      mergedTables.push({
        alias,
        tableId: alias,
        name: decl.name || alias,
        owned: true,
        ...(typeof decl.pagesEnabled === "boolean" ? { pagesEnabled: decl.pagesEnabled } : {}),
        fields,
        indexes,
      });

      deployTables.push(decl);
    } else {
      throw new Error(`Table "${alias}" must specify either \`owned: true\` or \`tableId\``);
    }
  }

  return {
    mergedSchema: {
      ...remoteSchema,
      tables: mergedTables,
    },
    deployTables,
  };
}

/**
 * Generates `.draftet/dataModel.d.ts` from a workspace App's `/schema` response so local IDEs
 * (VS Code, Cursor), coding agents, and pre-deploy TypeScript checks validate table aliases,
 * field names, select options, and existing named indexes + indexed fields.
 */
export function renderDataModelDts(schema) {
  const tables = schema.tables ?? [];
  const validAliases = new Set(tables.map((t) => t.alias));
  const docTypes = tables.map((table) => {
    const fields = (table.fields ?? [])
      .filter((f) => f.type !== "created_time")
      .map((f) =>
        f.type === "boolean"
          ? `    ${JSON.stringify(f.name)}: boolean;`
          : `    ${JSON.stringify(f.name)}?: ${fieldTsType(f, validAliases)} | null;`,
      )
      .join("\n");
    return `  ${JSON.stringify(table.alias)}: {\n    _id: Id<${JSON.stringify(table.alias)}>;\n    _creationTime: number;\n${fields}\n  };`;
  });

  const indexFieldTypes = tables.map((table) => {
    const fieldNameById = new Map((table.fields ?? []).map((f) => [f.id, f.name]));
    const usableIndexes = (table.indexes ?? []).filter((i) => i && i.name && (table.owned || !i.building));
    const entries = usableIndexes
      .map((i) => {
        const colNames = (i.fields ?? [])
          .map((col) => col.fieldName || fieldNameById.get(col.fieldId) || col.fieldId)
          .filter(Boolean);
        const colUnion = colNames.length > 0 ? tsStringUnion(colNames) : "never";
        return `    ${JSON.stringify(i.name)}: ${colUnion};`;
      });
    if (entries.length === 0) {
      return `  ${JSON.stringify(table.alias)}: Record<never, never>;`;
    }
    return `  ${JSON.stringify(table.alias)}: {\n${entries.join("\n")}\n  };`;
  });

  const indexNameTypes = tables.map((table) => {
    const names = (table.indexes ?? [])
      .filter((i) => i && i.name && (table.owned || !i.building))
      .map((i) => i.name);
    return `  ${JSON.stringify(table.alias)}: ${names.length > 0 ? tsStringUnion(names) : "never"};`;
  });

  const hasTables = tables.length > 0;
  const writableAliases = tables
    .filter((table) => table.owned !== false || table.hasWriteAccess !== false)
    .map((table) => table.alias);
  const writableUnion = writableAliases.length > 0 ? tsStringUnion(writableAliases) : "never";
  const queryOverloads = hasTables
    ? `  query<T extends TableName>(table: T): QueryChain<T>;`
    : `  query(table: string): FallbackQueryChain;`;
  const getOverloads = hasTables
    ? `  get<T extends TableName>(id: Id<T>): Promise<TableDocs[T] | null>;\n  get(id: string): Promise<Record<string, unknown> | null>;`
    : `  get(id: string): Promise<Record<string, unknown> | null>;`;
  const insertOverloads = hasTables
    ? `  insert<T extends WritableTableName>(table: T, doc: Partial<Omit<TableDocs[T], "_id" | "_creationTime">>): Promise<Id<T>>;`
    : `  insert(table: string, doc: Record<string, unknown>): Promise<string>;`;
  const patchOverloads = hasTables
    ? `  patch<I extends string>(id: I, doc: [BrandedTableOf<I>] extends [never] ? Record<string, unknown> : BrandedTableOf<I> extends WritableTableName ? Partial<Omit<TableDocs[BrandedTableOf<I>], "_id" | "_creationTime">> : never): Promise<void>;`
    : `  patch(id: string, doc: Record<string, unknown>): Promise<void>;`;
  const deleteOverloads = hasTables
    ? `  delete<I extends string>(id: [BrandedTableOf<I>] extends [never] ? I : BrandedTableOf<I> extends WritableTableName ? I : never): Promise<void>;`
    : `  delete(id: string): Promise<void>;`;

  return `// Auto-generated by draftet-app from workspace schema for "${schema.name || schema.appId}".
// Do not edit manually; run \`draftet-app codegen\` or \`draftet-app dev\` to refresh.

export interface TableDocs {
${docTypes.join("\n")}
}

export interface TableIndexFields {
${indexFieldTypes.join("\n")}
}

export interface TableIndexes {
${indexNameTypes.join("\n")}
}

export type TableName = keyof TableDocs;
export type WritableTableName = ${writableUnion};
export type Id<Table extends TableName = TableName> = string & { readonly __tableName?: Table };
type BrandedTableOf<I> = I extends { readonly __tableName?: infer T extends TableName } ? T : never;
export type Doc<Table extends TableName> = TableDocs[Table];
export type IndexFieldValue<V> = NonNullable<V> extends ReadonlyArray<infer U> ? U : NonNullable<V>;

export interface IndexRangeBuilder<Doc, F extends keyof Doc> {
  eq<K extends F>(field: K, value: IndexFieldValue<Doc[K]> | null): IndexRangeBuilder<Doc, F>;
  gt<K extends F>(field: K, value: IndexFieldValue<Doc[K]>): IndexRangeBuilder<Doc, F>;
  gte<K extends F>(field: K, value: IndexFieldValue<Doc[K]>): IndexRangeBuilder<Doc, F>;
  lt<K extends F>(field: K, value: IndexFieldValue<Doc[K]>): IndexRangeBuilder<Doc, F>;
  lte<K extends F>(field: K, value: IndexFieldValue<Doc[K]>): IndexRangeBuilder<Doc, F>;
}

export interface QueryChain<T extends TableName> {
  withIndex<I extends TableIndexes[T]>(
    name: I,
    range?: (
      q: IndexRangeBuilder<TableDocs[T], Extract<TableIndexFields[T][I], keyof TableDocs[T]>>
    ) => IndexRangeBuilder<TableDocs[T], Extract<TableIndexFields[T][I], keyof TableDocs[T]>>
  ): QueryChain<T>;
  order(dir: "asc" | "desc"): QueryChain<T>;
  take(n: number): Promise<TableDocs[T][]>;
  first(): Promise<TableDocs[T] | null>;
  collect(): Promise<TableDocs[T][]>;
  paginate(opts: { numItems: number; cursor?: string | null }): Promise<{ page: TableDocs[T][]; isDone: boolean; continueCursor: string | null }>;
}

export interface FallbackQueryChain {
  withIndex(name: string, range?: (q: IndexRangeBuilder<Record<string, unknown>, string>) => IndexRangeBuilder<Record<string, unknown>, string>): FallbackQueryChain;
  order(dir: "asc" | "desc"): FallbackQueryChain;
  take(n: number): Promise<Record<string, unknown>[]>;
  first(): Promise<Record<string, unknown> | null>;
  collect(): Promise<Record<string, unknown>[]>;
  paginate(opts: { numItems: number; cursor?: string | null }): Promise<{ page: Record<string, unknown>[]; isDone: boolean; continueCursor: string | null }>;
}

export interface DatabaseReader {
${queryOverloads}
${getOverloads}
}

export interface DatabaseWriter extends DatabaseReader {
${insertOverloads}
${patchOverloads}
${deleteOverloads}
}

export interface AuthGroup {
  id: string;
  name: string;
}

export interface AuthUser {
  id: string;
  name: string;
  email: string;
  avatar?: string | null;
  canEdit: boolean;
  canManage: boolean;
  groups: AuthGroup[];
}

export interface StoredFileAsset {
  id: string;
  url: string;
  filename: string;
  contentType: string;
  byteSize: number;
}

export interface UploadTokenResult {
  uploadToken: string;
  uploadUrl: string;
  expiresInSeconds: number;
}

export interface MutationFiles {
  generateUploadUrl(): Promise<UploadTokenResult>;
}

export interface ActionFiles extends MutationFiles {
  store(opts: { base64?: string; bytes?: Uint8Array | ArrayBuffer; filename?: string; contentType?: string }): Promise<StoredFileAsset>;
  storeFromUrl(url: string, opts?: { filename?: string }): Promise<StoredFileAsset>;
  delete(fileId: string): Promise<{ deleted: true }>;
}

export interface QueryCtx {
  db: DatabaseReader;
  auth: AuthUser | null;
  runQuery<Res = unknown>(ref: string, args?: Record<string, unknown>): Promise<Res>;
}

export interface MutationCtx {
  db: DatabaseWriter;
  auth: AuthUser | null;
  runQuery<Res = unknown>(ref: string, args?: Record<string, unknown>): Promise<Res>;
  runMutation<Res = unknown>(ref: string, args?: Record<string, unknown>): Promise<Res>;
  files: MutationFiles;
}

export interface ActionCtx {
  auth: AuthUser | null;
  runQuery<Res = unknown>(ref: string, args?: Record<string, unknown>): Promise<Res>;
  runMutation<Res = unknown>(ref: string, args?: Record<string, unknown>): Promise<Res>;
  files: ActionFiles;
}

declare global {
  type RegisteredFunction<
    Kind extends "query" | "mutation" | "action",
    Visibility extends "public" | "app" | "internal",
    Args,
    Res,
  > = {
    readonly __kind: Kind;
    readonly __visibility: Visibility;
    readonly __args: Args;
    readonly __return: Awaited<Res>;
  };
  type Validator<T, Optional extends boolean = false> = {
    readonly __type: T;
    readonly __optional: Optional;
  };
  type ValidatorType<V> = V extends Validator<infer T, any> ? T : unknown;
  type ArgsFromValidators<S extends Record<string, Validator<any, any>>> = {
    [K in keyof S as S[K] extends Validator<any, true> ? never : K]: ValidatorType<S[K]>;
  } & {
    [K in keyof S as S[K] extends Validator<any, true> ? K : never]?: ValidatorType<S[K]>;
  };
  const v: {
    string(): Validator<string>;
    number(): Validator<number>;
    boolean(): Validator<boolean>;
    null(): Validator<null>;
    any(): Validator<any>;
    id<T extends TableName = TableName>(): Validator<Id<T>>;
    literal<T extends string | number | boolean>(value: T): Validator<T>;
    optional<T>(validator: Validator<T, any>): Validator<T | undefined, true>;
    array<T>(validator: Validator<T, any>): Validator<T[]>;
    object<S extends Record<string, Validator<any, any>>>(fields: S): Validator<ArgsFromValidators<S>>;
    union<V extends Validator<any, any>[]>(...validators: V): Validator<ValidatorType<V[number]>>;
  };
  type QueryDef<Args, Res> =
    | ((ctx: QueryCtx, args: Args) => Promise<Res> | Res)
    | { handler: (ctx: QueryCtx, args: Args) => Promise<Res> | Res };
  type MutationDef<Args, Res> =
    | ((ctx: MutationCtx, args: Args) => Promise<Res> | Res)
    | { handler: (ctx: MutationCtx, args: Args) => Promise<Res> | Res };
  type ActionDef<Args, Res> =
    | ((ctx: ActionCtx, args: Args) => Promise<Res> | Res)
    | { handler: (ctx: ActionCtx, args: Args) => Promise<Res> | Res };
  /** Callable from everywhere (external OAuth clients, in-workspace app UIs, other functions, server keys). */
  function publicQuery<S extends Record<string, Validator<any, any>>, Res = unknown>(def: {
    args: S;
    handler: (ctx: QueryCtx, args: ArgsFromValidators<S>) => Promise<Res> | Res;
  }): RegisteredFunction<"query", "public", ArgsFromValidators<S>, Res>;
  function publicQuery<Args = Record<string, unknown>, Res = unknown>(
    def: QueryDef<Args, Res>,
  ): RegisteredFunction<"query", "public", Args, Res>;
  /** Callable only from in-workspace app UIs/embeds, other functions, and server keys. */
  function appQuery<S extends Record<string, Validator<any, any>>, Res = unknown>(def: {
    args: S;
    handler: (ctx: QueryCtx, args: ArgsFromValidators<S>) => Promise<Res> | Res;
  }): RegisteredFunction<"query", "app", ArgsFromValidators<S>, Res>;
  function appQuery<Args = Record<string, unknown>, Res = unknown>(
    def: QueryDef<Args, Res>,
  ): RegisteredFunction<"query", "app", Args, Res>;
  /** Callable only from other functions (ctx.runQuery) and full-access server keys. */
  function internalQuery<S extends Record<string, Validator<any, any>>, Res = unknown>(def: {
    args: S;
    handler: (ctx: QueryCtx, args: ArgsFromValidators<S>) => Promise<Res> | Res;
  }): RegisteredFunction<"query", "internal", ArgsFromValidators<S>, Res>;
  function internalQuery<Args = Record<string, unknown>, Res = unknown>(
    def: QueryDef<Args, Res>,
  ): RegisteredFunction<"query", "internal", Args, Res>;
  /** Callable from everywhere (external OAuth clients, in-workspace app UIs, other functions, server keys). */
  function publicMutation<S extends Record<string, Validator<any, any>>, Res = unknown>(def: {
    args: S;
    handler: (ctx: MutationCtx, args: ArgsFromValidators<S>) => Promise<Res> | Res;
  }): RegisteredFunction<"mutation", "public", ArgsFromValidators<S>, Res>;
  function publicMutation<Args = Record<string, unknown>, Res = unknown>(
    def: MutationDef<Args, Res>,
  ): RegisteredFunction<"mutation", "public", Args, Res>;
  /** Callable only from in-workspace app UIs/embeds, other functions, and server keys. */
  function appMutation<S extends Record<string, Validator<any, any>>, Res = unknown>(def: {
    args: S;
    handler: (ctx: MutationCtx, args: ArgsFromValidators<S>) => Promise<Res> | Res;
  }): RegisteredFunction<"mutation", "app", ArgsFromValidators<S>, Res>;
  function appMutation<Args = Record<string, unknown>, Res = unknown>(
    def: MutationDef<Args, Res>,
  ): RegisteredFunction<"mutation", "app", Args, Res>;
  /** Callable only from other functions (ctx.runMutation) and full-access server keys. */
  function internalMutation<S extends Record<string, Validator<any, any>>, Res = unknown>(def: {
    args: S;
    handler: (ctx: MutationCtx, args: ArgsFromValidators<S>) => Promise<Res> | Res;
  }): RegisteredFunction<"mutation", "internal", ArgsFromValidators<S>, Res>;
  function internalMutation<Args = Record<string, unknown>, Res = unknown>(
    def: MutationDef<Args, Res>,
  ): RegisteredFunction<"mutation", "internal", Args, Res>;
  /** Server-side action callable from everywhere. Runs outside a DB transaction; may use fetch() (per app network policy), ctx.files, ctx.runQuery, and ctx.runMutation. */
  function publicAction<S extends Record<string, Validator<any, any>>, Res = unknown>(def: {
    args: S;
    handler: (ctx: ActionCtx, args: ArgsFromValidators<S>) => Promise<Res> | Res;
  }): RegisteredFunction<"action", "public", ArgsFromValidators<S>, Res>;
  function publicAction<Args = Record<string, unknown>, Res = unknown>(
    def: ActionDef<Args, Res>,
  ): RegisteredFunction<"action", "public", Args, Res>;
  /** Server-side action callable from in-workspace app UIs/embeds and server keys. */
  function appAction<S extends Record<string, Validator<any, any>>, Res = unknown>(def: {
    args: S;
    handler: (ctx: ActionCtx, args: ArgsFromValidators<S>) => Promise<Res> | Res;
  }): RegisteredFunction<"action", "app", ArgsFromValidators<S>, Res>;
  function appAction<Args = Record<string, unknown>, Res = unknown>(
    def: ActionDef<Args, Res>,
  ): RegisteredFunction<"action", "app", Args, Res>;
  /** Server-side action callable only with full-access server keys. */
  function internalAction<S extends Record<string, Validator<any, any>>, Res = unknown>(def: {
    args: S;
    handler: (ctx: ActionCtx, args: ArgsFromValidators<S>) => Promise<Res> | Res;
  }): RegisteredFunction<"action", "internal", ArgsFromValidators<S>, Res>;
  function internalAction<Args = Record<string, unknown>, Res = unknown>(
    def: ActionDef<Args, Res>,
  ): RegisteredFunction<"action", "internal", Args, Res>;
}
`;
}

function buildApiTree(functions) {
  const root = Object.create(null);
  for (const fn of functions) {
    if (!fn || typeof fn.name !== "string" || !fn.name) continue;
    const kind = fn.kind === "mutation" ? "mutation" : fn.kind === "action" ? "action" : "query";
    const visibility = fn.visibility === "public" || fn.visibility === "internal" ? fn.visibility : "app";
    const colon = fn.name.lastIndexOf(":");
    const segments =
      colon > 0 && colon < fn.name.length - 1
        ? [...fn.name.slice(0, colon).split("/").filter(Boolean), fn.name.slice(colon + 1)]
        : [fn.name];
    if (segments.length === 0) continue;

    let cur = root;
    let conflict = false;
    for (let i = 0; i < segments.length - 1; i++) {
      const seg = segments[i];
      if (!(seg in cur)) {
        cur[seg] = Object.create(null);
      } else if (cur[seg].__leaf) {
        conflict = true;
        break;
      }
      cur = cur[seg];
    }
    if (conflict) continue;

    const leaf = segments[segments.length - 1];
    if (leaf in cur && !cur[leaf].__leaf) continue;
    cur[leaf] = { __leaf: true, name: fn.name, kind, visibility };
  }
  return root;
}

function resolveLocalFunctionImport(rootDir, functionsPath, fnName) {
  if (!rootDir || !functionsPath) return null;
  const resolvedBase = path.resolve(rootDir, functionsPath);
  if (!fs.existsSync(resolvedBase)) return null;
  const stat = fs.statSync(resolvedBase);

  let filePath = null;
  let exportName = fnName;
  if (stat.isDirectory()) {
    const colon = fnName.lastIndexOf(":");
    if (colon <= 0) return null;
    const modPath = fnName.slice(0, colon);
    exportName = fnName.slice(colon + 1);
    for (const ext of [".ts", ".tsx", ".mts", ".js", ".mjs"]) {
      const candidate = path.join(resolvedBase, `${modPath}${ext}`);
      if (fs.existsSync(candidate) && fs.statSync(candidate).isFile()) {
        filePath = candidate;
        break;
      }
    }
  } else {
    filePath = resolvedBase;
  }
  if (!filePath) return null;
  const dotDraftetDir = path.join(rootDir, ".draftet");
  let rel = path.relative(dotDraftetDir, filePath).replace(/\\/g, "/");
  rel = rel.replace(/\.(tsx|ts|mts|jsx|js|mjs)$/, "");
  if (!rel.startsWith(".")) rel = `./${rel}`;
  return { importPath: rel, exportName };
}

function renderApiTypeNode(node, indent = "  ", moduleRefByName = new Map()) {
  const keys = Object.keys(node).sort();
  if (keys.length === 0) return "";
  return keys
    .map((key) => {
      const val = node[key];
      if (val.__leaf) {
        const modRef = moduleRefByName.get(val.name);
        if (modRef) {
          return `${indent}readonly ${JSON.stringify(key)}: FunctionRefFrom<typeof ${modRef.alias}[${JSON.stringify(modRef.exportName)}], ${JSON.stringify(val.kind)}, ${JSON.stringify(val.name)}, ${JSON.stringify(val.visibility)}>;`;
        }
        return `${indent}readonly ${JSON.stringify(key)}: FunctionRef<${JSON.stringify(val.kind)}, ${JSON.stringify(val.name)}, ${JSON.stringify(val.visibility)}>;`;
      }
      const body = renderApiTypeNode(val, indent + "  ", moduleRefByName);
      return body
        ? `${indent}readonly ${JSON.stringify(key)}: {\n${body}\n${indent}};`
        : `${indent}readonly ${JSON.stringify(key)}: Record<string, never>;`;
    })
    .join("\n");
}

function renderApiValueNode(node, indent = "  ") {
  const keys = Object.keys(node).sort();
  if (keys.length === 0) return "Object.freeze({})";
  const lines = keys.map((key) => {
    const val = node[key];
    if (val.__leaf) {
      return `${indent}${JSON.stringify(key)}: ${JSON.stringify(val.name)},`;
    }
    return `${indent}${JSON.stringify(key)}: ${renderApiValueNode(val, indent + "  ")},`;
  });
  return `Object.freeze({\n${lines.join("\n")}\n${indent.slice(2)}})`;
}

/**
 * Generates `.draftet/api.d.ts` listing the app's deployed query/mutation names and typed `api`,
 * `publicApi`, and `internal` ref trees (inferring arg & return types from local `functions/`).
 */
export function renderApiDts(schema, { rootDir = null, functionsPath = null } = {}) {
  const fns = schema.functions ?? [];
  const uiFns = fns.filter((f) => f.visibility !== "internal");
  const publicFns = fns.filter((f) => f.visibility === "public");
  const internalFns = fns.filter((f) => f.visibility === "internal");
  const queries = fns.filter((f) => f.kind === "query").map((f) => f.name);
  const mutations = fns.filter((f) => f.kind === "mutation").map((f) => f.name);
  const actions = fns.filter((f) => f.kind === "action").map((f) => f.name);

  const importAliasByPath = new Map();
  const moduleRefByName = new Map();
  const importLines = [];
  if (rootDir && functionsPath) {
    for (const fn of fns) {
      const resolved = resolveLocalFunctionImport(rootDir, functionsPath, fn.name);
      if (!resolved) continue;
      let alias = importAliasByPath.get(resolved.importPath);
      if (!alias) {
        alias = `__fn_mod_${importAliasByPath.size}`;
        importAliasByPath.set(resolved.importPath, alias);
        importLines.push(`import type * as ${alias} from ${JSON.stringify(resolved.importPath)};`);
      }
      moduleRefByName.set(fn.name, { alias, exportName: resolved.exportName });
    }
  }

  const apiBody = renderApiTypeNode(buildApiTree(uiFns), "  ", moduleRefByName);
  const publicBody = renderApiTypeNode(buildApiTree(publicFns), "  ", moduleRefByName);
  const internalBody = renderApiTypeNode(buildApiTree(internalFns), "  ", moduleRefByName);
  const importsBlock = importLines.length > 0 ? `${importLines.join("\n")}\n\n` : "";

  return `// Auto-generated by draftet-app.
${importsBlock}export type FunctionVisibility = "public" | "app" | "internal";
export type FunctionRef<
  Kind extends "query" | "mutation" | "action",
  Name extends string,
  Visibility extends FunctionVisibility = FunctionVisibility,
  Args = Record<string, unknown>,
  Res = unknown,
> = Name & {
  readonly __kind?: Kind;
  readonly __visibility?: Visibility;
  readonly __args?: Args;
  readonly __return?: Res;
};
export type FunctionRefFrom<
  Fn,
  Kind extends "query" | "mutation" | "action",
  Name extends string,
  Visibility extends FunctionVisibility,
> = Fn extends { readonly __args: infer A; readonly __return: infer R }
  ? FunctionRef<Kind, Name, Visibility, A, R>
  : FunctionRef<Kind, Name, Visibility>;
export type FunctionArgs<Ref> = Ref extends { readonly __args?: infer A } ? A : Record<string, unknown>;
export type FunctionReturn<Ref> = Ref extends { readonly __return?: infer R } ? R : unknown;
export type AppQueryName = ${queries.length > 0 ? tsStringUnion(queries) : "string"};
export type AppMutationName = ${mutations.length > 0 ? tsStringUnion(mutations) : "string"};
export type AppActionName = ${actions.length > 0 ? tsStringUnion(actions) : "string"};
export type AppFunctionName = AppQueryName | AppMutationName | AppActionName;
export type AppUiEntry = ${(schema.uiEntries ?? []).length > 0 ? tsStringUnion(schema.uiEntries) : '"main"'};
export interface AppApi {${apiBody ? `\n${apiBody}\n` : ""}}
export interface PublicAppApi {${publicBody ? `\n${publicBody}\n` : ""}}
export interface InternalAppApi {${internalBody ? `\n${internalBody}\n` : ""}}
export declare const api: AppApi;
export declare const publicApi: PublicAppApi;
export declare const internal: InternalAppApi;
`;
}

/**
 * Generates `.draftet/api.js` exporting the runtime `api`, `publicApi`, and `internal` objects.
 */
export function renderApiJs(schema) {
  const fns = schema.functions ?? [];
  const apiTree = buildApiTree(fns.filter((f) => f.visibility !== "internal"));
  const publicTree = buildApiTree(fns.filter((f) => f.visibility === "public"));
  const internalTree = buildApiTree(fns.filter((f) => f.visibility === "internal"));
  return `// Auto-generated by draftet-app.
export const api = ${renderApiValueNode(apiTree)};
export const publicApi = ${renderApiValueNode(publicTree)};
export const internal = ${renderApiValueNode(internalTree)};
`;
}

export function renderSchemaDts() {
  const body = fs
    .readFileSync(new URL("./schema.d.ts", import.meta.url), "utf8")
    .trim()
    .replace(/^export declare /gm, "export ");
  const moduleBody = body
    .split("\n")
    .map((line) => (line ? `  ${line}` : ""))
    .join("\n");
  return `// Auto-generated by draftet-app.
declare module "@draftet/app/schema" {
${moduleBody}
}
`;
}

export function renderReactDts() {
  const clientBody = fs
    .readFileSync(new URL("./client.d.ts", import.meta.url), "utf8")
    .trim();
  const reactBody = fs
    .readFileSync(new URL("./react.d.ts", import.meta.url), "utf8")
    .trim()
    .replace(/^import type \{[^}]+\} from "\.\/client\.js";\s*/m, "");

  const indent = (text) =>
    text
      .split("\n")
      .map((line) => (line ? `  ${line}` : ""))
      .join("\n");

  return `// Auto-generated by draftet-app.
declare module "@draftet/app/client" {
${indent(clientBody)}
}
declare module "@draftet/app/react" {
  import type { EmbeddedAppClient, EmbeddedAppFile, EmbeddedAppPerson, EmbeddedAppUser } from "@draftet/app/client";
${indent(reactBody)}
}
`;
}

export function writeCodegen(rootDir, schema, { functionsPath = "functions" } = {}) {
  const outDir = path.join(rootDir, ".draftet");
  fs.mkdirSync(outDir, { recursive: true });
  fs.writeFileSync(path.join(outDir, "dataModel.d.ts"), renderDataModelDts(schema), "utf8");
  fs.writeFileSync(path.join(outDir, "api.d.ts"), renderApiDts(schema, { rootDir, functionsPath }), "utf8");
  fs.writeFileSync(path.join(outDir, "api.js"), renderApiJs(schema), "utf8");
  fs.writeFileSync(path.join(outDir, "schema.d.ts"), renderSchemaDts(), "utf8");
  fs.writeFileSync(path.join(outDir, "react.d.ts"), renderReactDts(), "utf8");
  return outDir;
}
