import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { bundleFunctions, bundleUiEntries, discoverLocalFunctions } from "./bundler.mjs";
import { prepareTablesForDeploy, renderApiDts, renderApiJs, renderDataModelDts, writeCodegen } from "./codegen.mjs";
import { buildAppAuthorizeUrl, createClient, createPkceChallenge, createServerClient } from "./client.mjs";
import { loadConfig } from "./config.mjs";
import { typecheckFunctions } from "./typecheck.mjs";

function makeTempDir() {
  return fs.mkdtempSync(path.join(os.tmpdir(), "draftet-app-cli-test-"));
}

test("bundleFunctions namespaces multi-file TypeScript modules without export collisions", async () => {
  const dir = makeTempDir();
  fs.mkdirSync(path.join(dir, "functions", "admin"), { recursive: true });
  fs.writeFileSync(
    path.join(dir, "functions", "helpers.ts"),
    `export function clamp(n: number): number { return Math.max(0, Math.min(100, n)); }\n`,
  );
  fs.writeFileSync(
    path.join(dir, "functions", "projects.ts"),
    `import { clamp } from "./helpers";
export const list = publicQuery(async (ctx: any) => {
  const rows = await ctx.db.query("projects").collect();
  return rows.map((r: any) => ({ _id: r._id, progress: clamp(r.Progress ?? 0) }));
});
`,
  );
  fs.writeFileSync(
    path.join(dir, "functions", "tasks.ts"),
    `export const list = appQuery(async (ctx: any) => ctx.db.query("tasks").collect());
export const create = appMutation(async (ctx: any, args: { name: string }) => ctx.db.insert("tasks", { Name: args.name }));
`,
  );
  fs.writeFileSync(
    path.join(dir, "functions", "admin", "users.ts"),
    `export const list = internalQuery(async (ctx: any) => [ctx.auth?.email]);\n`,
  );

  const esm = await bundleFunctions(dir, "functions");
  assert.ok(esm.includes("__modules"));
  assert.ok(esm.includes('"projects"'));
  assert.ok(esm.includes('"tasks"'));
  assert.ok(esm.includes('"admin/users"'));
  assert.ok(esm.includes("Math.min(100"));
  assert.ok(!esm.includes(": number"));

  const discovered = discoverLocalFunctions(dir, "functions");
  assert.deepEqual(discovered, [
    { name: "admin/users:list", kind: "query", visibility: "internal" },
    { name: "projects:list", kind: "query", visibility: "public" },
    { name: "tasks:create", kind: "mutation", visibility: "app" },
    { name: "tasks:list", kind: "query", visibility: "app" },
  ]);

  // Duplicate module paths (same relative name with different extensions) fail loudly.
  fs.writeFileSync(path.join(dir, "functions", "tasks.js"), `export const dup = appQuery(() => 1);\n`);
  await assert.rejects(() => bundleFunctions(dir, "functions"), /Duplicate function module path "tasks"/);
});

test("bundleUiEntries inlines local CSS and bundled TS scripts into self-contained HTML", async () => {
  const dir = makeTempDir();
  fs.mkdirSync(path.join(dir, "ui"), { recursive: true });
  fs.writeFileSync(path.join(dir, "ui", "styles.css"), `h1 { color: var(--foreground); }\n`);
  fs.writeFileSync(
    path.join(dir, "ui", "main.ts"),
    `const msg: string = "Hello </script> world";\ndocument.body.dataset.msg = msg;\n`,
  );
  fs.writeFileSync(
    path.join(dir, "ui", "main.html"),
    `<link rel="stylesheet" href="./styles.css"><h1>Portal</h1><script type="module" src="./main.ts"></script>`,
  );
  fs.writeFileSync(path.join(dir, "ui", "widget.ts"), `document.getElementById("root")!.textContent = "Widget";`);

  const ui = await bundleUiEntries(dir, { main: "ui/main.html", widget: "ui/widget.ts" });
  assert.ok(ui.main.includes("<style>h1 { color: var(--foreground); }"));
  assert.ok(ui.main.includes("Hello <\\/script> world"));
  assert.ok(!ui.main.includes('src="./main.ts"'));
  assert.ok(!ui.main.includes('href="./styles.css"'));
  assert.ok(ui.widget.includes('<div id="root"></div>'));
  assert.ok(ui.widget.includes("Widget"));
});

test("codegen emits exact table fields, select option unions, named indexes, and API names", () => {
  const dir = makeTempDir();
  const schema = {
    appId: "app-1",
    name: "Client Portal",
    uiEntries: ["main", "widget"],
    tables: [
      {
        alias: "projects",
        fields: [
          { id: "f1", name: "Title", type: "title", options: [] },
          { id: "f2", name: "Status", type: "select", options: [{ id: "o1", name: "Planned" }, { id: "o2", name: "Done" }] },
          { id: "f3", name: "Progress", type: "number", options: [] },
          { id: "f4", name: "Client", type: "person", options: [] },
        ],
        indexes: [{ id: "i1", name: "by_client", building: false, fields: [] }],
      },
    ],
    functions: [
      { name: "projects:myProjects", kind: "query", visibility: "public" },
      { name: "admin/milestones:approve", kind: "mutation", visibility: "app" },
      { name: "billing:sync", kind: "mutation", visibility: "internal" },
    ],
  };

  const dts = renderDataModelDts(schema);
  assert.ok(dts.includes('"projects": {'));
  assert.ok(dts.includes('"Status"?: "Planned" | "Done" | null;'));
  assert.ok(dts.includes('"Progress"?: number | null;'));
  assert.ok(dts.includes('"Client"?: string[] | null;'));
  assert.ok(dts.includes('"projects": "by_client";'));
  assert.ok(dts.includes('groups: AuthGroup[];'));

  const apiDts = renderApiDts(schema);
  assert.ok(apiDts.includes('export type AppQueryName = "projects:myProjects";'));
  assert.ok(apiDts.includes('export type AppMutationName = "admin/milestones:approve" | "billing:sync";'));
  assert.ok(apiDts.includes('export type AppUiEntry = "main" | "widget";'));
  assert.ok(apiDts.includes('readonly "myProjects": FunctionRef<"query", "projects:myProjects", "public">;'));
  assert.ok(apiDts.includes('readonly "approve": FunctionRef<"mutation", "admin/milestones:approve", "app">;'));
  assert.ok(apiDts.includes('readonly "sync": FunctionRef<"mutation", "billing:sync", "internal">;'));
  assert.ok(apiDts.includes("export interface PublicAppApi {"));
  assert.ok(apiDts.includes("export interface InternalAppApi {"));

  const apiJs = renderApiJs(schema);
  assert.ok(apiJs.includes('"myProjects": "projects:myProjects"'));
  assert.ok(apiJs.includes('"approve": "admin/milestones:approve"'));
  assert.ok(apiJs.includes("export const publicApi ="));
  assert.ok(apiJs.includes("export const internal ="));
  assert.ok(apiJs.includes('"sync": "billing:sync"'));

  const outDir = writeCodegen(dir, schema);
  assert.ok(fs.existsSync(path.join(outDir, "dataModel.d.ts")));
  assert.ok(fs.existsSync(path.join(outDir, "api.d.ts")));
  assert.ok(fs.existsSync(path.join(outDir, "api.js")));
});

test("UI TypeScript entries can import runtime `api` refs from `.draftet/api`", async () => {
  const dir = makeTempDir();
  fs.mkdirSync(path.join(dir, "ui"), { recursive: true });
  writeCodegen(dir, {
    appId: "app-2",
    name: "Tasks",
    uiEntries: ["main"],
    tables: [],
    functions: [
      { name: "tasks:list", kind: "query", visibility: "app" },
      { name: "admin/users:list", kind: "query", visibility: "public" },
    ],
  });
  fs.writeFileSync(
    path.join(dir, "ui", "main.ts"),
    `import { api } from "../.draftet/api";\ndocument.body.dataset.fn = api.tasks.list + "," + api.admin.users.list;\n`,
  );
  const ui = await bundleUiEntries(dir, { main: "ui/main.ts" });
  assert.ok(ui.main.includes("tasks:list"));
  assert.ok(ui.main.includes("admin/users:list"));
});

test("createClient (OAuth) and createServerClient (server key) call external endpoints with distinct credentials", async () => {
  const calls = [];
  const origFetch = globalThis.fetch;
  globalThis.fetch = async (url, init) => {
    calls.push({ url, init, body: JSON.parse(init.body) });
    return new Response(JSON.stringify({ status: "ok", result: { ok: true } }), { status: 200 });
  };
  try {
    const client = createClient({ url: "https://example.test/", appId: "app-42", accessToken: "oauth_access_xyz" });
    const q = await client.query("myProjects", { limit: 10 });
    const m = await client.mutation("submit", { rating: 5 });

    assert.deepEqual(q, { ok: true });
    assert.deepEqual(m, { ok: true });
    assert.equal(calls[0].url, "https://example.test/api/app/v1/app-42/query");
    assert.equal(calls[0].init.headers.Authorization, "Bearer oauth_access_xyz");
    assert.equal(calls[1].url, "https://example.test/api/app/v1/app-42/mutation");
    assert.equal(typeof calls[1].body.requestId, "string");

    const server = createServerClient({ url: "https://example.test/", appId: "app-42", key: "dk_server_secret" });
    await server.query("internal:report", {});
    assert.equal(calls[2].init.headers.Authorization, "Bearer dk_server_secret");

    assert.throws(
      () => createServerClient({ url: "https://example.test/", appId: "app-42", key: "not_a_server_key" }),
      /dk_server_/,
    );

    const pkce = await createPkceChallenge();
    assert.ok(pkce.verifier.length >= 43);
    assert.equal(pkce.method, "S256");
    const authUrl = buildAppAuthorizeUrl({
      url: "https://example.test/",
      clientId: "client-1",
      redirectUri: "http://localhost:3000/callback",
      codeChallenge: pkce.challenge,
      state: "st-1",
    });
    assert.ok(authUrl.startsWith("https://example.test/oauth/app/authorize?"));
    assert.ok(authUrl.includes("code_challenge_method=S256"));
    assert.ok(authUrl.includes("state=st-1"));
  } finally {
    globalThis.fetch = origFetch;
  }
});

test("draftet-app init scaffolds Convex-style .env.local, schema.ts, namespaced functions, UI, and concise AGENTS.md", async () => {
  const dir = makeTempDir();
  const bin = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../bin/draftet-app.mjs");
  execFileSync("node", [bin, "init", "--app", "app-99", "--url", "https://example.test"], { cwd: dir });
  assert.ok(!fs.existsSync(path.join(dir, "draftet.config.json")));
  assert.ok(fs.existsSync(path.join(dir, ".env.local")));
  assert.ok(fs.existsSync(path.join(dir, "schema.ts")));
  assert.ok(fs.existsSync(path.join(dir, ".draftet/schema.d.ts")));
  assert.ok(fs.existsSync(path.join(dir, "functions/responses.ts")));
  assert.ok(fs.existsSync(path.join(dir, "ui/main.html")));

  const cfg = await loadConfig(dir);
  assert.equal(cfg.url, "https://example.test");
  assert.equal(cfg.appId, "app-99");
  assert.deepEqual(cfg.ui, { main: "ui/main.html" });
  assert.equal(cfg.tables.length, 1);
  assert.equal(cfg.tables[0].alias, "responses");
  assert.equal(cfg.tables[0].pagesEnabled, false);
  assert.deepEqual(cfg.tables[0].indexes, { by_respondent: ["Respondent"] });

  const html = fs.readFileSync(path.join(dir, "ui/main.html"), "utf8");
  assert.ok(html.includes('"responses:count"'));
  assert.ok(html.includes('"responses:submit"'));
  const agents = fs.readFileSync(path.join(dir, "AGENTS.md"), "utf8");
  assert.ok(agents.includes("data-variant"));
  assert.ok(agents.includes("data-badge"));
  assert.ok(agents.includes("data-card"));
  assert.ok(agents.includes("tasks:list"));
  assert.ok(agents.includes("schema.ts"));

  const portalDir = makeTempDir();
  execFileSync("node", [bin, "init", "--app", "app-100", "--url", "https://example.test", "--template", "portal"], {
    cwd: portalDir,
  });
  assert.ok(fs.existsSync(path.join(portalDir, "schema.ts")));
  assert.ok(fs.existsSync(path.join(portalDir, "functions/projects.ts")));
  assert.ok(fs.readFileSync(path.join(portalDir, "ui/main.html"), "utf8").includes('"projects:myProjects"'));
});

test("prepareTablesForDeploy enforces external read-only schemas, attaches schemaHash, and typechecks against live external schemas", () => {
  const remoteSchema = {
    appId: "app-b",
    name: "Consumer",
    uiEntries: ["main"],
    tables: [],
    extraTables: {
      "tbl-ext-1": {
        tableId: "tbl-ext-1",
        name: "Projects",
        owned: false,
        ownerKind: "app",
        ownerAppId: "app-a",
        schemaHash: "hash_v1",
        fields: [
          { id: "f1", name: "Name", type: "title", options: [] },
          { id: "f2", name: "Status", type: "select", options: [{ id: "o1", name: "Planned" }, { id: "o2", name: "Done" }] },
          { id: "f3", name: "Client", type: "person", options: [] },
        ],
        indexes: [
          { id: "i1", name: "by_client", building: false, fields: [{ fieldId: "f3", fieldName: "Client", direction: "asc" }] },
        ],
      },
    },
    functions: [],
  };

  // External table declaring fields or indexes is rejected locally.
  assert.throws(
    () =>
      prepareTablesForDeploy(remoteSchema, [
        { alias: "projects", tableId: "tbl-ext-1", indexes: { by_status: ["Status"] } },
      ]),
    /schema-read-only/,
  );

  const { mergedSchema, deployTables } = prepareTablesForDeploy(remoteSchema, [
    { alias: "projects", tableId: "tbl-ext-1" },
    {
      alias: "notes",
      owned: true,
      name: "Notes",
      fields: [{ name: "Body", type: "text" }],
      indexes: { by_body: ["Body"] },
    },
  ]);

  assert.deepEqual(deployTables[0], { alias: "projects", tableId: "tbl-ext-1", schemaHash: "hash_v1" });
  assert.equal(mergedSchema.tables.length, 2);

  // Typecheck passes when functions match external & owned schemas (including person index eq).
  const dir = makeTempDir();
  fs.mkdirSync(path.join(dir, "functions"), { recursive: true });
  writeCodegen(dir, mergedSchema);
  fs.writeFileSync(
    path.join(dir, "functions", "index.ts"),
    `export const myProjects = appQuery(async (ctx) => {
  const rows = await ctx.db
    .query("projects")
    .withIndex("by_client", (q) => q.eq("Client", ctx.auth!.id))
    .collect();
  return rows.map((r) => ({ id: r._id, status: r.Status }));
});
export const addNote = appMutation(async (ctx) => {
  return await ctx.db.insert("notes", { Name: "Hi", Body: "World" });
});
`,
  );
  const ok = typecheckFunctions(dir, "functions");
  assert.equal(ok.checked, 1);

  // If external table drops `by_client` index, typecheck fails before deploy!
  const driftedRemote = {
    ...remoteSchema,
    extraTables: {
      "tbl-ext-1": {
        ...remoteSchema.extraTables["tbl-ext-1"],
        schemaHash: "hash_v2",
        indexes: [],
      },
    },
  };
  const { mergedSchema: drifted } = prepareTablesForDeploy(driftedRemote, [
    { alias: "projects", tableId: "tbl-ext-1" },
    {
      alias: "notes",
      owned: true,
      name: "Notes",
      fields: [{ name: "Body", type: "text" }],
      indexes: { by_body: ["Body"] },
    },
  ]);
  writeCodegen(dir, drifted);
  assert.throws(() => typecheckFunctions(dir, "functions"), /TypeScript check failed/);

  // Staged owned indexes and building external indexes are excluded from TypeScript index types.
  const buildingRemote = {
    ...remoteSchema,
    extraTables: {
      "tbl-ext-1": {
        ...remoteSchema.extraTables["tbl-ext-1"],
        schemaHash: "hash_v3",
        indexes: [
          { id: "i1", name: "by_client", building: true, fields: [{ fieldId: "f3", fieldName: "Client", direction: "asc" }] },
        ],
      },
    },
  };
  const { mergedSchema: stagedMerged } = prepareTablesForDeploy(buildingRemote, [
    { alias: "projects", tableId: "tbl-ext-1" },
    {
      alias: "notes",
      owned: true,
      name: "Notes",
      fields: [{ name: "Body", type: "text" }],
      indexes: { by_body: { fields: ["Body"], staged: true } },
    },
  ]);
  const stagedDts = renderDataModelDts(stagedMerged);
  assert.ok(stagedDts.includes('"projects": never;'));
  assert.ok(stagedDts.includes('"notes": never;'));
});

test("bundleFunctions throws on missing explicitly configured path and returns undefined when default is absent", async () => {
  const dir = makeTempDir();
  assert.equal(await bundleFunctions(dir, "functions", { required: false }), undefined);
  await assert.rejects(
    () => bundleFunctions(dir, "src/typo-functions", { required: true }),
    /Functions path not found/,
  );
});

test("codegen types datetime fields as epoch-ms numbers for reads, writes, and index ranges", () => {
  const dir = makeTempDir();
  const schema = {
    appId: "app-dates",
    name: "Planner",
    uiEntries: ["main"],
    tables: [
      {
        alias: "events",
        fields: [
          { id: "f1", name: "Title", type: "title", options: [] },
          { id: "f2", name: "Start", type: "datetime", options: [] },
          { id: "f3", name: "End", type: "datetime", options: [] },
        ],
        indexes: [
          {
            id: "i1",
            name: "by_start",
            building: false,
            fields: [{ fieldId: "f2", fieldName: "Start", direction: "asc" }],
          },
          {
            id: "i2",
            name: "by_end",
            building: false,
            fields: [{ fieldId: "f3", fieldName: "End", direction: "asc" }],
          },
        ],
      },
    ],
    functions: [],
  };

  const dts = renderDataModelDts(schema);
  assert.ok(dts.includes('"Start"?: number | null;'));
  assert.ok(dts.includes('"End"?: number | null;'));

  writeCodegen(dir, schema);
  fs.mkdirSync(path.join(dir, "functions"), { recursive: true });
  fs.writeFileSync(
    path.join(dir, "functions", "events.ts"),
    `export const listUpcoming = publicQuery(async (ctx) => {
  const rows = await ctx.db
    .query("events")
    .withIndex("by_start", (q) => q.gte("Start", Date.UTC(2026, 10, 1)))
    .collect();
  return rows.map((r) => ({
    id: r._id,
    durationMs: r.Start != null && r.End != null ? r.End - r.Start : 0,
  }));
});

export const createEvent = appMutation(async (ctx) => {
  return await ctx.db.insert("events", {
    Title: "Launch",
    Start: Date.UTC(2026, 10, 13, 14, 0),
    End: Date.UTC(2026, 10, 13, 17, 0),
  });
});
`,
  );

  const ok = typecheckFunctions(dir, "functions");
  assert.equal(ok.checked, 1);
});

test("codegen types last_edited_time as number, boolean as non-nullable, and relation/unique_id indexes", () => {
  const dir = makeTempDir();
  const schema = {
    appId: "app-types",
    name: "Types App",
    tables: [
      {
        alias: "tasks",
        tableId: "t-tasks",
        name: "Tasks",
        fields: [
          { id: "f1", name: "Title", type: "title", options: [] },
          { id: "f2", name: "Done", type: "boolean", options: [] },
          { id: "f3", name: "Unique ID", type: "unique_id", options: [] },
          { id: "f4", name: "Parent", type: "relation", options: [] },
          { id: "f5", name: "Last edited time", type: "last_edited_time", options: [] },
          { id: "f6", name: "Start", type: "datetime", options: [] },
        ],
        indexes: [
          {
            id: "i1",
            name: "by_uid",
            building: false,
            fields: [{ fieldId: "f3", fieldName: "Unique ID", direction: "asc" }],
          },
          {
            id: "i2",
            name: "by_parent",
            building: false,
            fields: [{ fieldId: "f4", fieldName: "Parent", direction: "asc" }],
          },
          {
            id: "i3",
            name: "by_start",
            building: false,
            fields: [{ fieldId: "f6", fieldName: "Start", direction: "asc" }],
          },
        ],
      },
    ],
    functions: [],
  };

  const dts = renderDataModelDts(schema);
  assert.ok(dts.includes('"Done": boolean;'));
  assert.ok(dts.includes('"Last edited time"?: number | null;'));
  assert.ok(dts.includes('"Unique ID"?: string | null;'));
  assert.ok(dts.includes('"Parent"?: string[] | null;'));

  writeCodegen(dir, schema);
  fs.mkdirSync(path.join(dir, "functions"), { recursive: true });
  fs.writeFileSync(
    path.join(dir, "functions", "tasks.ts"),
    `export const getByUid = publicQuery(async (ctx, { uid }: { uid: string }) => {
  const row = await ctx.db
    .query("tasks")
    .withIndex("by_uid", (q) => q.eq("Unique ID", uid))
    .first();
  if (!row) return null;
  const done: boolean = row.Done;
  const edited: number = row["Last edited time"] ?? row._creationTime;
  return { id: row._id, done, edited };
});

export const childrenOf = appQuery(async (ctx, { parentId }: { parentId: string }) => {
  return await ctx.db
    .query("tasks")
    .withIndex("by_parent", (q) => q.eq("Parent", parentId))
    .collect();
});

export const atStart = internalQuery(async (ctx, { ts }: { ts: number | null }) => {
  return await ctx.db
    .query("tasks")
    .withIndex("by_start", (q) => q.eq("Start", ts))
    .collect();
});

export const createTask = appMutation(async (ctx) => {
  const existing = await ctx.runQuery("tasks:atStart", { ts: null });
  return { id: await ctx.db.insert("tasks", { Title: "Check boolean optional on insert" }), existing };
});
`,
  );

  const ok = typecheckFunctions(dir, "functions");
  assert.equal(ok.checked, 1);

  // Bare `query(...)` is no longer declared as a global and fails typechecking.
  fs.writeFileSync(path.join(dir, "functions", "bad.ts"), `export const oops = query(async () => 1);\n`);
  assert.throws(() => typecheckFunctions(dir, "functions"), /TypeScript check failed/);
});

test("prepareTablesForDeploy validates pagesEnabled on owned and external tables", () => {
  const remoteSchema = {
    appId: "app-pages",
    name: "Pages App",
    uiEntries: [],
    tables: [],
    extraTables: {
      "tbl-ext": {
        tableId: "tbl-ext",
        name: "External",
        owned: false,
        schemaHash: "hash_1",
        fields: [{ id: "f1", name: "Name", type: "title", options: [] }],
        indexes: [],
      },
    },
    functions: [],
  };

  assert.throws(
    () => prepareTablesForDeploy(remoteSchema, [{ alias: "ext", tableId: "tbl-ext", pagesEnabled: false }]),
    /schema-read-only/,
  );

  assert.throws(
    () => prepareTablesForDeploy(remoteSchema, [{ alias: "logs", owned: true, pagesEnabled: "no" }]),
    /must be a boolean/,
  );

  const { mergedSchema, deployTables } = prepareTablesForDeploy(remoteSchema, [
    { alias: "logs", owned: true, name: "Logs", pagesEnabled: false, fields: [{ name: "Msg", type: "text" }] },
  ]);
  assert.equal(mergedSchema.tables[0].pagesEnabled, false);
  assert.equal(deployTables[0].pagesEnabled, false);
});

test("zero-config Convex-style project loads functions/schema.ts, .env.local, ui/ auto-discovery, and typechecks schema.ts", async () => {
  const dir = makeTempDir();
  fs.mkdirSync(path.join(dir, "functions"), { recursive: true });
  fs.mkdirSync(path.join(dir, "ui"), { recursive: true });

  fs.writeFileSync(
    path.join(dir, ".env.local"),
    `DRAFTET_URL=https://local.example\nDRAFTET_APP_ID=app-convex\nDRAFTET_DEPLOY_KEY=dk_deploy_secret\n`,
  );

  fs.writeFileSync(
    path.join(dir, "functions", "schema.ts"),
    `import { defineSchema, defineTable, externalTable, f } from "@draftet/app/schema";

export default defineSchema({
  events: defineTable(
    {
      Kind: f.select(["Click", "View"]),
      Count: f.number(),
    },
    { name: "Events", pagesEnabled: false },
  )
    .index("by_kind", ["Kind"])
    .index("by_count", [{ field: "Count", direction: "desc" }], { staged: true }),
  projects: externalTable("tbl-ext-99"),
});
`,
  );

  fs.writeFileSync(
    path.join(dir, "functions", "events.ts"),
    `export const list = publicQuery(async (ctx) => ctx.db.query("events").withIndex("by_kind", (q) => q.eq("Kind", "Click")).collect());\n`,
  );

  // ui/main.html references ./main.ts, so main.ts should NOT become a duplicate UI entry; widget.tsx is standalone.
  fs.writeFileSync(path.join(dir, "ui", "main.ts"), `console.log("main");\n`);
  fs.writeFileSync(path.join(dir, "ui", "main.html"), `<script type="module" src="./main.ts"></script>\n`);
  fs.writeFileSync(path.join(dir, "ui", "widget.tsx"), `console.log("widget");\n`);

  const cfg = await loadConfig(dir);
  assert.equal(cfg.url, "https://local.example");
  assert.equal(cfg.appId, "app-convex");
  assert.equal(cfg.deployKey, "dk_deploy_secret");
  assert.deepEqual(cfg.ui, { main: "ui/main.html", widget: "ui/widget.tsx" });
  assert.equal(cfg.tables.length, 2);
  assert.equal(cfg.tables[0].alias, "events");
  assert.equal(cfg.tables[0].pagesEnabled, false);
  assert.deepEqual(cfg.tables[0].indexes, {
    by_kind: ["Kind"],
    by_count: { fields: [{ field: "Count", direction: "desc" }], staged: true },
  });
  assert.deepEqual(cfg.tables[1], { alias: "projects", tableId: "tbl-ext-99" });

  // functions/schema.ts must NOT be bundled into V8 functions.
  const esm = await bundleFunctions(dir, cfg.functions);
  assert.ok(!esm.includes("defineSchema"));
  assert.ok(esm.includes('"events"'));

  // Typecheck passes on both functions/schema.ts and functions/events.ts!
  const { mergedSchema } = prepareTablesForDeploy(
    {
      appId: "app-convex",
      name: "Convex Style",
      uiEntries: ["main", "widget"],
      tables: [],
      extraTables: {
        "tbl-ext-99": {
          tableId: "tbl-ext-99",
          name: "Projects",
          owned: false,
          schemaHash: "h1",
          fields: [{ id: "f1", name: "Name", type: "title", options: [] }],
          indexes: [],
        },
      },
      functions: [],
    },
    cfg.tables,
  );
  writeCodegen(dir, mergedSchema);
  const ok = typecheckFunctions(dir, cfg.functions, { schemaFile: cfg.schemaFile });
  assert.equal(ok.checked, 2);

  // Typo in schema.ts index field name fails TypeScript check!
  fs.writeFileSync(
    path.join(dir, "functions", "schema.ts"),
    `import { defineSchema, defineTable, f } from "@draftet/app/schema";
export default defineSchema({
  events: defineTable({ Kind: f.text() }).index("bad", ["NonExistentField"]),
});
`,
  );
  assert.throws(
    () => typecheckFunctions(dir, cfg.functions, { schemaFile: cfg.schemaFile }),
    /TypeScript check failed/,
  );

  // Having both schema.ts and draftet.config.json `tables` fails clearly.
  fs.writeFileSync(
    path.join(dir, "draftet.config.json"),
    JSON.stringify({ tables: [{ alias: "dup", owned: true }] }),
  );
  await assert.rejects(() => loadConfig(dir), /define tables in one place/);
});

test("draftet-app CLI supports react template, --json output, check, preview server, and bundled SKILL.md", async () => {
  const { execFileSync } = await import("node:child_process");
  const { startPreviewServer } = await import("./preview.mjs");
  const cliPath = path.resolve(new URL("../bin/draftet-app.mjs", import.meta.url).pathname);

  // Bundled agent skill & docs exist inside packages/app-cli.
  const skillPath = path.resolve(new URL("../skills/draftet-app/SKILL.md", import.meta.url).pathname);
  assert.ok(fs.existsSync(skillPath));
  assert.ok(fs.readFileSync(skillPath, "utf8").includes("@draftet/app/react"));

  // 1. `draftet-app init --template react --json` scaffolds TSX + package.json + .draftet/react.d.ts.
  const reactDir = makeTempDir();
  const initOut = execFileSync(
    process.execPath,
    [cliPath, "init", "--app", "app-react-1", "--url", "http://localhost:4000", "--template", "react", "--dir", reactDir, "--json"],
    { encoding: "utf8" },
  );
  const initJson = JSON.parse(initOut);
  assert.equal(initJson.ok, true);
  assert.equal(initJson.template, "react");
  assert.equal(initJson.uiEntry, "ui/main.tsx");
  assert.ok(fs.existsSync(path.join(reactDir, "ui", "main.tsx")));
  assert.ok(fs.existsSync(path.join(reactDir, "package.json")));
  assert.ok(fs.existsSync(path.join(reactDir, "tsconfig.json")));
  assert.ok(fs.existsSync(path.join(reactDir, ".draftet", "react.d.ts")));

  // 2. `draftet-app check --json` validates & bundles a survey app locally without needing a deploy key.
  const surveyDir = makeTempDir();
  execFileSync(
    process.execPath,
    [cliPath, "init", "--app", "app-survey-1", "--url", "http://localhost:4000", "--template", "survey", "--dir", surveyDir, "--json"],
    { encoding: "utf8" },
  );
  const checkOut = execFileSync(
    process.execPath,
    [cliPath, "check", "--dir", surveyDir, "--json"],
    { encoding: "utf8" },
  );
  const checkJson = JSON.parse(checkOut);
  assert.equal(checkJson.ok, true);
  assert.deepEqual(checkJson.uiEntries, ["main"]);
  assert.ok(checkJson.functions.some((f) => f.name === "responses:submit"));
  assert.ok(checkJson.uiSizes.main > 0);

  // 3. Local preview server renders shell and bundled frame in light & dark modes.
  const preview = await startPreviewServer({ rootDir: surveyDir, port: 0 });
  try {
    const shellRes = await fetch(preview.url);
    assert.equal(shellRes.status, 200);
    const shellHtml = await shellRes.text();
    assert.ok(shellHtml.includes("draftet-app preview"));

    const frameRes = await fetch(`${preview.url}/frame?entry=main&mode=dark`);
    assert.equal(frameRes.status, 200);
    const frameHtml = await frameRes.text();
    assert.ok(frameHtml.includes("--color-scheme:dark"));
    assert.ok(frameHtml.includes("Quick Survey"));
  } finally {
    preview.server.close();
  }
});

test("draftet-app fixes: deploy key prefix check, safe init, production UI minify, @draftet/app/schema in functions, same-schema relations, typed db.get & api inference, and preview props", async () => {
  const { execFileSync } = await import("node:child_process");
  const { createDeployApi } = await import("./api.mjs");
  const { defineSchema, defineTable, f } = await import("./schema.mjs");
  const { startPreviewServer } = await import("./preview.mjs");
  const cliPath = path.resolve(new URL("../bin/draftet-app.mjs", import.meta.url).pathname);

  // 1. createDeployApi rejects dk_server_ keys upfront with a clear hint.
  assert.throws(
    () => createDeployApi({ url: "http://localhost:4000", appId: "app-1", deployKey: "dk_server_abc" }),
    /deploy key starting with "dk_deploy_".*dk_server_/,
  );

  // 2. f.relation(tableAlias) validates target aliases inside defineSchema.
  const goodSchema = defineSchema({
    mealPlan: defineTable({ Recipe: f.relation("recipes", { cardinality: "one" }) }),
    recipes: defineTable({ Cuisine: f.text() }),
  });
  assert.equal(goodSchema.tables[0].fields[0].config.targetTableAlias, "recipes");
  assert.throws(
    () => defineSchema({ mealPlan: defineTable({ Recipe: f.relation("missing") }) }),
    /unknown table alias "missing"/,
  );

  // 3. draftet-app init preserves existing .env.local unless --force is passed.
  const safeDir = makeTempDir();
  fs.writeFileSync(path.join(safeDir, ".env.local"), "DRAFTET_DEPLOY_KEY=dk_deploy_keep_me\n", "utf8");
  const initOut = JSON.parse(
    execFileSync(
      process.execPath,
      [cliPath, "init", "--app", "app-keep", "--url", "http://localhost:4000", "--template", "survey", "--dir", safeDir, "--json"],
      { encoding: "utf8" },
    ),
  );
  assert.equal(initOut.envPreserved, true);
  assert.ok(fs.readFileSync(path.join(safeDir, ".env.local"), "utf8").includes("dk_deploy_keep_me"));

  // 4. Production UI bundling minifies & strips process.env.NODE_ENV dev branches;
  //    bundleFunctions resolves `@draftet/app/schema`; typed Id<T>, db.get, and api inference typecheck cleanly.
  const appDir = makeTempDir();
  fs.mkdirSync(path.join(appDir, "functions"), { recursive: true });
  fs.mkdirSync(path.join(appDir, "ui"), { recursive: true });
  fs.writeFileSync(
    path.join(appDir, "schema.ts"),
    `import { defineSchema, defineTable, f } from "@draftet/app/schema";
export const CATEGORIES = ["Breakfast", "Dinner"] as const;
export default defineSchema({
  recipes: defineTable({ Category: f.select(["Breakfast", "Dinner"]), Minutes: f.number() }),
  plan: defineTable({ Recipe: f.relation("recipes", { cardinality: "one" }) }),
});
`,
  );
  fs.writeFileSync(
    path.join(appDir, "functions", "recipes.ts"),
    `import { CATEGORIES } from "../schema";
export const list = appQuery({
  args: { category: v.optional(v.string()) },
  handler: async (ctx, args) => {
    const rows = await ctx.db.query("recipes").collect();
    if (rows[0]) {
      const same = await ctx.db.get(rows[0]._id);
      const mins: number = same?.Minutes ?? 0;
      void mins;
    }
    return { categories: [...CATEGORIES], count: rows.length, filter: args.category ?? null };
  },
});
`,
  );
  fs.writeFileSync(
    path.join(appDir, "ui", "main.ts"),
    `import { api } from "../.draftet/api";
import type { FunctionReturn } from "../.draftet/api";
type ListRes = FunctionReturn<typeof api.recipes.list>;
const mode = process.env.NODE_ENV === "production" ? "PROD_OK" : "DEV_ONLY_MARKER";
const sample: ListRes = { categories: ["Breakfast"], count: 1, filter: null };
console.log(mode, sample.count);
`,
  );

  const checkRes = JSON.parse(
    execFileSync(process.execPath, [cliPath, "check", "--dir", appDir, "--json"], { encoding: "utf8" }),
  );
  assert.equal(checkRes.ok, true);
  assert.equal(checkRes.uiFilesChecked, 1);

  const bundledHtml = await bundleUiEntries(appDir, { main: "ui/main.ts" });
  assert.ok(bundledHtml.main.includes("PROD_OK"));
  assert.ok(!bundledHtml.main.includes("DEV_ONLY_MARKER"));

  // 5. Preview server passes custom props via option and query string into window.app.props.
  const preview = await startPreviewServer({ rootDir: appDir, props: { tab: "plan" }, port: 0 });
  try {
    const frameRes = await fetch(`${preview.url}/frame?entry=main&props=${encodeURIComponent(JSON.stringify({ tab: "shop" }))}`);
    assert.equal(frameRes.status, 200);
    const frameHtml = await frameRes.text();
    assert.ok(frameHtml.includes('"tab":"shop"'));
  } finally {
    preview.server.close();
  }
});

test("discovers publicAction/appAction/internalAction, generates typed refs, and typechecks useAction + ActionCtx", () => {
  const appDir = makeTempDir();
  fs.mkdirSync(path.join(appDir, "functions"), { recursive: true });
  fs.mkdirSync(path.join(appDir, "ui"), { recursive: true });

  fs.writeFileSync(
    path.join(appDir, "schema.ts"),
    `import { defineSchema, defineTable, f } from "@draftet/app/schema";
export default defineSchema({
  recipes: defineTable({ Cover: f.file({ cardinality: "one" }) }),
});
`,
    "utf8",
  );

  fs.writeFileSync(
    path.join(appDir, "functions/importer.ts"),
    `import { internal } from "../.draftet/api";

export const save = internalMutation({
  args: { title: v.string(), coverId: v.string() },
  handler: async (ctx, args) => {
    const upload = await ctx.files.generateUploadUrl();
    const id = await ctx.db.insert("recipes", { Name: args.title, Cover: [args.coverId] });
    return { id, uploadToken: upload.uploadToken };
  },
});

export const importUrl = appAction({
  args: { url: v.string() },
  handler: async (ctx, args) => {
    const res = await fetch(args.url);
    const text = await res.text();
    const img = await ctx.files.storeFromUrl(args.url, { filename: "cover.png" });
    await ctx.runMutation(internal.importer.save, { title: text.slice(0, 40), coverId: img.id });
    return { coverId: img.id, ok: res.ok };
  },
});

export const cleanupFile = appAction({
  args: { fileId: v.string() },
  handler: async (ctx, args) => ctx.files.delete(args.fileId),
});

export const ping = publicAction({
  args: { msg: v.string() },
  handler: async (_ctx, args) => ({ echo: args.msg }),
});
`,
    "utf8",
  );

  fs.writeFileSync(
    path.join(appDir, "ui/main.ts"),
    `import { useAction, useFileUrl, useUsers } from "@draftet/app/react";
import { api } from "../.draftet/api";

export function testHookTypes() {
  const { run } = useAction(api.importer.importUrl);
  const { data: users } = useUsers();
  const src: string | null = useFileUrl(users?.[0]?.avatar ?? null);
  const res: Promise<{ coverId: string; ok: boolean }> = run({ url: "https://example.com" });
  return { src, res };
}
`,
    "utf8",
  );

  const discovered = discoverLocalFunctions(appDir, "functions");
  assert.deepEqual(discovered, [
    { name: "importer:cleanupFile", kind: "action", visibility: "app" },
    { name: "importer:importUrl", kind: "action", visibility: "app" },
    { name: "importer:ping", kind: "action", visibility: "public" },
    { name: "importer:save", kind: "mutation", visibility: "internal" },
  ]);

  const schema = {
    appId: "app-action-test",
    name: "Action App",
    uiEntries: ["main"],
    tables: [{ alias: "recipes", tableId: "recipes", name: "Recipes", owned: true, fields: [{ id: "1", name: "Name", type: "title" }, { id: "2", name: "Cover", type: "file" }], indexes: [] }],
    functions: discovered,
  };
  writeCodegen(appDir, schema, { functionsPath: "functions" });

  const apiDts = fs.readFileSync(path.join(appDir, ".draftet/api.d.ts"), "utf8");
  assert.ok(apiDts.includes('export type AppActionName = "importer:cleanupFile" | "importer:importUrl" | "importer:ping";'));

  const checkRes = typecheckFunctions(appDir, "functions", { uiEntries: { main: "ui/main.ts" } });
  assert.equal(checkRes.checked, 2);
  assert.equal(checkRes.uiChecked, 1);
});

test("prepareTablesForDeploy requires shared external table access and types read-only external tables as non-writable", () => {
  const dir = makeTempDir();
  fs.mkdirSync(path.join(dir, "functions"), { recursive: true });

  const remoteUnshared = {
    appId: "app-ro",
    name: "Reader App",
    tables: [],
    extraTables: {},
    functions: [],
  };

  assert.throws(
    () => prepareTablesForDeploy(remoteUnshared, [{ alias: "projects", tableId: "tbl-unshared" }]),
    /has not been shared with "Reader App"/,
  );

  const remoteReadOnly = {
    appId: "app-ro",
    name: "Reader App",
    tables: [],
    extraTables: {
      "tbl-ro": {
        tableId: "tbl-ro",
        name: "Projects",
        owned: false,
        hasReadAccess: true,
        hasWriteAccess: false,
        schemaHash: "hash-ro",
        fields: [{ id: "f1", name: "Name", type: "title", options: [] }],
        indexes: [],
      },
    },
    functions: [],
  };

  const { mergedSchema } = prepareTablesForDeploy(remoteReadOnly, [
    { alias: "notes", owned: true, fields: [{ name: "Body", type: "text" }] },
    { alias: "projects", tableId: "tbl-ro" },
  ]);
  writeCodegen(dir, mergedSchema, { functionsPath: "functions" });

  // Reading the read-only external table and writing to the owned table compiles cleanly.
  fs.writeFileSync(
    path.join(dir, "functions", "ok.ts"),
    `export const sync = appMutation(async (ctx) => {
  const projects = await ctx.db.query("projects").collect();
  const id = await ctx.db.insert("notes", { Name: projects[0]?.Name ?? "None", Body: "ok" });
  await ctx.db.patch(id, { Body: "updated" });
  await ctx.db.delete(id);
  return projects.length;
});\n`,
  );
  assert.equal(typecheckFunctions(dir, "functions").checked, 1);

  // Inserting into the read-only external table fails TypeScript typecheck.
  fs.writeFileSync(
    path.join(dir, "functions", "bad_insert.ts"),
    `export const bad = appMutation(async (ctx) => {
  await ctx.db.insert("projects", { Name: "Nope" });
});\n`,
  );
  assert.throws(() => typecheckFunctions(dir, "functions"), /projects/);
  fs.unlinkSync(path.join(dir, "functions", "bad_insert.ts"));

  // Patching a read-only external table's Id fails TypeScript typecheck.
  fs.writeFileSync(
    path.join(dir, "functions", "bad_patch.ts"),
    `export const bad = appMutation(async (ctx) => {
  const first = await ctx.db.query("projects").first();
  if (first) await ctx.db.patch(first._id, { Name: "Nope" });
});\n`,
  );
  assert.throws(() => typecheckFunctions(dir, "functions"));
  fs.unlinkSync(path.join(dir, "functions", "bad_patch.ts"));

  // Deleting a read-only external table's Id fails TypeScript typecheck.
  fs.writeFileSync(
    path.join(dir, "functions", "bad_delete.ts"),
    `export const bad = appMutation(async (ctx) => {
  const first = await ctx.db.query("projects").first();
  if (first) await ctx.db.delete(first._id);
});\n`,
  );
  assert.throws(() => typecheckFunctions(dir, "functions"));
});

test("draftet-app multi-workspace auth store, device login, create, link, safe init, tables, and CLI-authenticated deploy/call", async () => {
  const http = await import("node:http");
  const { execFile } = await import("node:child_process");
  const { promisify } = await import("node:util");
  const execFileAsync = promisify(execFile);
  const {
    saveProfile,
    listProfiles,
    resolveProfile,
    setDefaultProfile,
    resolveDeployToken,
    resolveCallToken,
  } = await import("./auth.mjs");

  const cliPath = path.resolve(new URL("../bin/draftet-app.mjs", import.meta.url).pathname);
  const authPath = path.join(makeTempDir(), "auth.json");
  const prevAuthPath = process.env.N_APP_AUTH_PATH;
  process.env.N_APP_AUTH_PATH = authPath;

  try {
    // 1. Multi-workspace + multi-server profile resolution
    saveProfile({
      url: "https://work.example.test",
      workspaceId: "ws-work",
      workspaceName: "Work Co",
      workspaceSlug: "work",
      userId: "u1",
      userName: "Alice",
      userEmail: "alice@work.test",
      token: "dk_cli_work_token",
      tokenPrefix: "dk_cli_work",
    });
    saveProfile({
      url: "https://personal.example.test",
      workspaceId: "ws-priv",
      workspaceName: "Personal",
      workspaceSlug: "personal",
      userId: "u2",
      userName: "Alice",
      userEmail: "alice@home.test",
      token: "dk_cli_priv_token",
      tokenPrefix: "dk_cli_priv",
    });

    assert.equal(listProfiles().length, 2);
    // Exact (url, workspaceId) always resolves the matching workspace even if default is different.
    assert.equal(
      resolveProfile({ url: "https://work.example.test", workspaceId: "ws-work" }).token,
      "dk_cli_work_token",
    );
    assert.equal(
      resolveProfile({ url: "https://personal.example.test", workspaceId: "ws-priv" }).token,
      "dk_cli_priv_token",
    );
    setDefaultProfile("work");
    assert.equal(resolveProfile().workspaceId, "ws-work");
    // Deploy key overrides CLI token when present; CLI token is used otherwise.
    assert.equal(
      resolveDeployToken({ url: "https://work.example.test", workspaceId: "ws-work", deployKey: "dk_deploy_ci" }).token,
      "dk_deploy_ci",
    );
    assert.equal(
      resolveDeployToken({ url: "https://work.example.test", workspaceId: "ws-work", deployKey: "" }).token,
      "dk_cli_work_token",
    );
    assert.equal(
      resolveCallToken({ url: "https://personal.example.test", workspaceId: "ws-priv", serverKey: "" }).token,
      "dk_cli_priv_token",
    );

    // 2. Live mock HTTP server testing `create`, `link`, safe `init`, `tables`, `tables share`, `call`
    const requests = [];
    const server = http.createServer((req, res) => {
      let raw = "";
      req.on("data", (chunk) => { raw += chunk; });
      req.on("end", () => {
        const body = raw ? JSON.parse(raw) : {};
        requests.push({ method: req.method, url: req.url, auth: req.headers.authorization, body });
        res.setHeader("Content-Type", "application/json");
        if (req.method === "POST" && req.url === "/api/cli/v1/apps") {
          res.statusCode = 201;
          res.end(JSON.stringify({
            app: {
              id: "app-created-1",
              name: body.name,
              icon: body.icon ?? null,
              spaceId: "sp-1",
              spaceName: "General",
              spaceKind: "shared",
              workspaceId: "ws-mock",
            },
          }));
          return;
        }
        if (req.method === "GET" && req.url === "/api/cli/v1/apps") {
          res.end(JSON.stringify({
            apps: [
              { id: "app-created-1", name: "My CRM", spaceName: "General", spaceKind: "shared", canEdit: true, liveVersion: 2 },
            ],
          }));
          return;
        }
        if (req.method === "GET" && req.url === "/api/cli/v1/apps/app-created-1/tables") {
          res.end(JSON.stringify({
            tables: [
              { tableId: "tbl-1", name: "Contacts", parentName: "General", ownedByOtherApp: false, hasReadAccess: false, hasAppAccess: false },
            ],
            sharedTables: [],
            boundTables: [],
          }));
          return;
        }
        if (req.method === "POST" && req.url === "/api/cli/v1/apps/app-created-1/tables/tbl-1/share") {
          res.end(JSON.stringify({ status: "ok", tableId: "tbl-1", access: body.access }));
          return;
        }
        if (req.method === "POST" && req.url === "/api/app/v1/app-created-1/query") {
          res.end(JSON.stringify({ status: "ok", result: { hello: body.args?.who ?? "world" } }));
          return;
        }
        res.statusCode = 404;
        res.end(JSON.stringify({ error: "not found" }));
      });
    });
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    const port = server.address().port;
    const mockUrl = `http://127.0.0.1:${port}`;

    try {
      saveProfile({
        url: mockUrl,
        workspaceId: "ws-mock",
        workspaceName: "Mock Space",
        workspaceSlug: "mock",
        userId: "u-mock",
        userName: "Dev",
        userEmail: "dev@mock.test",
        token: "dk_cli_mock_secret",
        tokenPrefix: "dk_cli_mock",
      });

      const runCli = async (args) => {
        const { stdout } = await execFileAsync(process.execPath, [cliPath, ...args, "--json"], {
          encoding: "utf8",
          env: { ...process.env, N_APP_AUTH_PATH: authPath },
        });
        return JSON.parse(stdout);
      };

      // `draftet-app create` creates remote app and scaffolds project with DRAFTET_WORKSPACE_ID (no deploy key needed)
      const projDir = makeTempDir();
      const created = await runCli(["create", "My CRM", "--icon", "📇", "--workspace", "mock", "--template", "react", "--dir", projDir]);
      assert.equal(created.ok, true);
      assert.equal(created.app.id, "app-created-1");
      const envText = fs.readFileSync(path.join(projDir, ".env.local"), "utf8");
      assert.ok(envText.includes("DRAFTET_WORKSPACE_ID=ws-mock"));
      assert.ok(envText.includes("DRAFTET_APP_ID=app-created-1"));
      assert.ok(!envText.includes("dk_cli_mock_secret"));

      // Safe `draftet-app init` refuses to overwrite existing schema.ts without --force
      await assert.rejects(
        () =>
          execFileAsync(process.execPath, [cliPath, "init", "--app", "app-created-1", "--url", mockUrl, "--dir", projDir], {
            encoding: "utf8",
            env: { ...process.env, N_APP_AUTH_PATH: authPath },
          }),
        /already contains schema\.ts/,
      );

      // `draftet-app link` links an existing dir without touching schema.ts
      fs.writeFileSync(path.join(projDir, "schema.ts"), "// custom schema\n", "utf8");
      const linked = await runCli(["link", "--app", "app-created-1", "--workspace", "mock", "--dir", projDir]);
      assert.equal(linked.ok, true);
      assert.equal(fs.readFileSync(path.join(projDir, "schema.ts"), "utf8"), "// custom schema\n");

      // `draftet-app tables` & `draftet-app tables share`
      const listedTables = await runCli(["tables", "--dir", projDir]);
      assert.equal(listedTables.tables[0].tableId, "tbl-1");
      const shared = await runCli(["tables", "share", "tbl-1", "--access", "read", "--dir", projDir]);
      assert.equal(shared.access, "read");
      assert.ok(shared.snippet.includes('externalTable("tbl-1")'));

      // `draftet-app call` works via CLI login without DRAFTET_SERVER_KEY
      const called = await runCli(["call", "tasks:list", '{"who":"cli"}', "--dir", projDir]);
      assert.deepEqual(called.result, { hello: "cli" });
      assert.equal(requests.at(-1).auth, "Bearer dk_cli_mock_secret");
    } finally {
      server.closeAllConnections?.();
      server.close();
    }
  } finally {
    if (prevAuthPath === undefined) delete process.env.N_APP_AUTH_PATH;
    else process.env.N_APP_AUTH_PATH = prevAuthPath;
  }
});
