#!/usr/bin/env node
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import readline from "node:readline/promises";
import { createCliApi, createDeployApi } from "../src/api.mjs";
import {
  clearAuthStore,
  listProfiles,
  normalizeServerUrl,
  removeProfile,
  resolveCallToken,
  resolveDeployToken,
  resolveProfile,
  saveProfile,
  setDefaultProfile,
} from "../src/auth.mjs";
import { bundleFunctions, bundleUiEntries, discoverLocalFunctions } from "../src/bundler.mjs";
import { createClient, createServerClient } from "../src/client.mjs";
import { prepareTablesForDeploy, writeCodegen } from "../src/codegen.mjs";
import { loadConfig } from "../src/config.mjs";
import { startPreviewServer } from "../src/preview.mjs";
import { typecheckFunctions } from "../src/typecheck.mjs";

const BOOLEAN_FLAGS = new Set([
  "json",
  "force",
  "all",
  "no-open",
  "noOpen",
  "allow-destructive",
  "allowDestructive",
  "no-typecheck",
  "skipTypecheck",
  "no-wait",
  "noWait",
]);

function parseFlags(argv) {
  const flags = {};
  const positional = [];
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg.startsWith("--")) {
      const eq = arg.indexOf("=");
      if (eq > 2) {
        flags[arg.slice(2, eq)] = arg.slice(eq + 1);
      } else {
        const key = arg.slice(2);
        const next = argv[i + 1];
        if (!BOOLEAN_FLAGS.has(key) && next && !next.startsWith("--")) {
          flags[key] = next;
          i++;
        } else {
          flags[key] = true;
        }
      }
    } else {
      positional.push(arg);
    }
  }
  return { flags, positional };
}

function outputResult(jsonMode, payload, humanMessage) {
  if (jsonMode) {
    console.log(JSON.stringify(payload, null, 2));
  } else if (humanMessage) {
    console.log(humanMessage);
  }
}

function tryOpenBrowser(targetUrl) {
  try {
    const cmd = process.platform === "darwin" ? "open" : process.platform === "win32" ? "cmd" : "xdg-open";
    const args = process.platform === "win32" ? ["/c", "start", "", targetUrl] : [targetUrl];
    const child = spawn(cmd, args, { detached: true, stdio: "ignore" });
    child.on("error", () => {});
    child.unref();
  } catch {
    // Ignore on headless/SSH environments.
  }
}

function slugifyAlias(name) {
  const slug = String(name || "")
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "_")
    .replace(/^_+|_+$/g, "");
  if (!slug) return "table";
  return /^[a-z_]/.test(slug) ? slug : `t_${slug}`;
}

function upsertEnvLocal(rootDir, updates) {
  const envPath = path.join(rootDir, ".env.local");
  const lines = fs.existsSync(envPath) ? fs.readFileSync(envPath, "utf8").split(/\r?\n/) : [];
  const remaining = new Map(Object.entries(updates).filter(([, value]) => value !== undefined && value !== null));
  const nextLines = lines.map((line) => {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) return line;
    const cleaned = trimmed.startsWith("export ") ? trimmed.slice(7).trim() : trimmed;
    const eq = cleaned.indexOf("=");
    if (eq <= 0) return line;
    const key = cleaned.slice(0, eq).trim();
    if (!remaining.has(key)) return line;
    const val = remaining.get(key);
    remaining.delete(key);
    return `${key}=${val}`;
  });
  while (nextLines.length > 0 && nextLines[nextLines.length - 1] === "") nextLines.pop();
  for (const [key, val] of remaining.entries()) {
    nextLines.push(`${key}=${val}`);
  }
  fs.writeFileSync(envPath, `${nextLines.join("\n")}\n`, "utf8");
  return envPath;
}

function scaffold(
  rootDir,
  {
    appId,
    url,
    workspaceId = "",
    deployKey = "",
    template = "survey",
    json = false,
    force = false,
    quiet = false,
    existingDeployments = null,
  },
) {
  const schemaPath = path.join(rootDir, "schema.ts");
  if (!force && fs.existsSync(schemaPath)) {
    throw new Error(
      `Directory already contains schema.ts (${rootDir}). Use \`draftet-app link --app ${appId}\` to link an existing project without overwriting code, or pass --force to overwrite starter files.`,
    );
  }

  fs.mkdirSync(path.join(rootDir, "functions"), { recursive: true });
  fs.mkdirSync(path.join(rootDir, "ui"), { recursive: true });

  const envPath = path.join(rootDir, ".env.local");
  const envPreserved = !force && fs.existsSync(envPath);
  if (!envPreserved) {
    const lines = [
      `DRAFTET_URL=${url}`,
      ...(workspaceId ? [`DRAFTET_WORKSPACE_ID=${workspaceId}`] : []),
      `DRAFTET_APP_ID=${appId}`,
      "# Auth: run `draftet-app login --url " + url + "` once (stored in ~/.config/draftet-app/auth.json).",
      "# For CI or single-app sandboxing, set a deploy key from App -> Settings:",
      deployKey ? `DRAFTET_DEPLOY_KEY=${deployKey}` : "# DRAFTET_DEPLOY_KEY=dk_deploy_...",
      "# Optional server key (dk_server_...) for headless `draftet-app call` without CLI login:",
      "# DRAFTET_SERVER_KEY=dk_server_...",
      "",
    ];
    fs.writeFileSync(envPath, lines.join("\n"), "utf8");
  }

  const isReact = template === "react";
  const schemaTs =
    isReact
      ? `import { defineSchema, defineTable, f } from "@draftet/app/schema";

export default defineSchema({
  tasks: defineTable(
    {
      Status: f.select(["Todo", "In Progress", "Done"]),
      Priority: f.select(["Low", "Medium", "High"]),
      Owner: f.person(),
    },
    { name: "Tasks" },
  ).index("by_status", ["Status"]),
});
`
      : template === "portal"
      ? `import { defineSchema, defineTable, f } from "@draftet/app/schema";

export default defineSchema({
  projects: defineTable(
    {
      Status: f.select(["Planned", "In Progress", "Done"]),
      Progress: f.number(),
      Client: f.person(),
      "Internal Notes": f.text(),
    },
    { name: "Projects" },
  ).index("by_client", ["Client"]),
});
`
      : `import { defineSchema, defineTable, f } from "@draftet/app/schema";

export default defineSchema({
  responses: defineTable(
    {
      Rating: f.number(),
      Comment: f.text(),
      Respondent: f.person(),
    },
    { name: "Responses", pagesEnabled: false },
  ).index("by_respondent", ["Respondent"]),
});
`;
  fs.writeFileSync(path.join(rootDir, "schema.ts"), schemaTs, "utf8");

  const fnSource =
    isReact
      ? `export const list = appQuery({
  args: { status: v.optional(v.string()) },
  handler: async (ctx, args) => {
    const rows = args.status
      ? await ctx.db
          .query("tasks")
          .withIndex("by_status", (q) => q.eq("Status", args.status!))
          .collect()
      : await ctx.db.query("tasks").take(100);
    return rows.map((r) => ({
      _id: r._id,
      Name: r.Name,
      Status: r.Status ?? "Todo",
      Priority: r.Priority ?? "Medium",
    }));
  },
});

export const create = appMutation({
  args: { title: v.string(), priority: v.optional(v.string()) },
  handler: async (ctx, args) => {
    const id = await ctx.db.insert("tasks", {
      Name: args.title,
      Status: "Todo",
      Priority: args.priority ?? "Medium",
      ...(ctx.auth ? { Owner: [ctx.auth.id] } : {}),
    });
    return { id };
  },
});

export const setStatus = appMutation({
  args: { id: v.string(), status: v.string() },
  handler: async (ctx, args) => {
    await ctx.db.patch(args.id, { Status: args.status });
    return { ok: true };
  },
});
`
      : template === "portal"
      ? `export const myProjects = appQuery(async (ctx) => {
  if (!ctx.auth) return [];
  const rows = await ctx.db
    .query("projects")
    .withIndex("by_client", (q) => q.eq("Client", ctx.auth.id))
    .collect();
  return rows.map((r) => ({
    _id: r._id,
    Name: r.Name,
    Status: r.Status,
    Progress: r.Progress ?? 0,
  }));
});
`
      : `export const submit = appMutation({
  args: { title: v.string(), rating: v.number(), comment: v.optional(v.string()) },
  handler: async (ctx, args) => {
    const id = await ctx.db.insert("responses", {
      Name: args.title,
      Rating: args.rating,
      Comment: args.comment ?? "",
      ...(ctx.auth ? { Respondent: [ctx.auth.id] } : {}),
    });
    return { id };
  },
});

export const count = appQuery(async (ctx) => {
  const rows = await ctx.db.query("responses").collect();
  return { total: rows.length };
});
`;

  const fnFile = isReact ? "tasks.ts" : template === "portal" ? "projects.ts" : "responses.ts";
  fs.writeFileSync(path.join(rootDir, "functions", fnFile), fnSource, "utf8");

  if (isReact) {
    const mainTsx = `import React, { useState } from "react";
import { createRoot } from "react-dom/client";
import { useQuery, useMutation, useUser, openRow } from "@draftet/app/react";
import { api } from "../.draftet/api";

type TaskRow = { _id: string; Name: string; Status: string; Priority: string };
const STATUSES = ["Todo", "In Progress", "Done"] as const;
const TONE: Record<string, string> = { Todo: "gray", "In Progress": "blue", Done: "green" };

function App() {
  const [filter, setFilter] = useState<string>("");
  const [title, setTitle] = useState("");
  const user = useUser();
  const { data: tasks, loading, error } = useQuery<TaskRow[]>(
    api.tasks.list,
    filter ? { status: filter } : {},
  );
  const { mutate: createTask, pending: creating } = useMutation(api.tasks.create);
  const { mutate: setStatus } = useMutation(api.tasks.setStatus);

  async function onSubmit(e: React.FormEvent) {
    e.preventDefault();
    const trimmed = title.trim();
    if (!trimmed) return;
    await createTask({ title: trimmed });
    setTitle("");
  }

  return (
    <div style={{ display: "grid", gap: 14 }}>
      <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 8 }}>
        <h1>Tasks</h1>
        {user && <span data-badge data-tone="gray">{user.name}</span>}
      </div>

      <div data-tabs>
        <button type="button" aria-selected={filter === ""} onClick={() => setFilter("")}>All</button>
        {STATUSES.map((s) => (
          <button key={s} type="button" aria-selected={filter === s} onClick={() => setFilter(s)}>{s}</button>
        ))}
      </div>

      <form onSubmit={onSubmit} style={{ display: "flex", gap: 8 }}>
        <input
          style={{ flex: 1 }}
          placeholder="Add a task…"
          value={title}
          onChange={(e) => setTitle(e.target.value)}
          disabled={creating}
        />
        <button type="submit" disabled={creating || !title.trim()}>Add</button>
      </form>

      {error && <p style={{ color: "var(--destructive)" }}>{error.message}</p>}
      {loading && !tasks && <p style={{ color: "var(--muted-foreground)" }}>Loading…</p>}

      <div style={{ display: "grid", gap: 8 }}>
        {(tasks ?? []).map((task) => {
          const next = STATUSES[(STATUSES.indexOf(task.Status as (typeof STATUSES)[number]) + 1) % STATUSES.length];
          return (
            <div key={task._id} data-card style={{ display: "flex", alignItems: "center", gap: 10 }}>
              <button type="button" data-variant="ghost" style={{ padding: "2px 6px" }} onClick={() => openRow(task._id)}>
                <strong>{task.Name || "Untitled"}</strong>
              </button>
              <span data-badge data-tone={TONE[task.Status] ?? "gray"} style={{ marginLeft: "auto" }}>{task.Status}</span>
              <button type="button" data-variant="secondary" onClick={() => setStatus({ id: task._id, status: next })}>
                → {next}
              </button>
            </div>
          );
        })}
        {tasks && tasks.length === 0 && (
          <p style={{ color: "var(--muted-foreground)" }}>No tasks yet.</p>
        )}
      </div>
    </div>
  );
}

createRoot(document.getElementById("root")!).render(<App />);
`;
    fs.writeFileSync(path.join(rootDir, "ui", "main.tsx"), mainTsx, "utf8");

    if (!fs.existsSync(path.join(rootDir, "package.json"))) {
      fs.writeFileSync(
        path.join(rootDir, "package.json"),
        JSON.stringify(
          {
            name: "draftet-app-project",
            private: true,
            type: "module",
            scripts: {
              check: "draftet-app check",
              preview: "draftet-app preview",
              dev: "draftet-app dev",
              deploy: "draftet-app deploy",
            },
            devDependencies: {
              react: "^19.0.0",
              "react-dom": "^19.0.0",
              "@types/react": "^19.0.0",
              "@types/react-dom": "^19.0.0",
              typescript: "^5.7.0",
            },
          },
          null,
          2,
        ) + "\n",
        "utf8",
      );
    }

    if (!fs.existsSync(path.join(rootDir, "tsconfig.json"))) {
      fs.writeFileSync(
        path.join(rootDir, "tsconfig.json"),
        JSON.stringify(
          {
            compilerOptions: {
              target: "ES2022",
              module: "ESNext",
              moduleResolution: "Bundler",
              jsx: "react-jsx",
              strict: true,
              noEmit: true,
              skipLibCheck: true,
            },
            include: ["schema.ts", "functions/**/*", "ui/**/*", ".draftet/**/*.d.ts"],
          },
          null,
          2,
        ) + "\n",
        "utf8",
      );
    }
  } else {
    const uiHtml =
      template === "portal"
        ? `<h1>My Projects</h1>
<div id="list" style="display:grid;gap:8px">Loading…</div>
<script>
  window.app.subscribe("projects:myProjects", {}, (rows) => {
    const el = document.getElementById("list");
    if (!rows.length) { el.textContent = "No projects assigned to you yet."; return; }
    el.innerHTML = rows.map((r) =>
      \`<div data-card style="display:flex;justify-content:space-between;align-items:center;gap:8px">
        <strong>\${r.Name || "Untitled"}</strong>
        <span data-badge data-tone="blue">\${r.Status || "—"} · \${r.Progress ?? 0}%</span>
      </div>\`
    ).join("");
  });
</script>
`
        : `<h1>Quick Survey</h1>
<p id="count" style="color:var(--muted-foreground);margin-bottom:12px"></p>
<form id="form" data-card style="display:grid;gap:8px;max-width:440px">
  <input name="title" placeholder="Your headline" required />
  <input name="rating" type="number" min="1" max="5" value="5" required />
  <textarea name="comment" placeholder="Any feedback?"></textarea>
  <div><button type="submit">Submit</button></div>
</form>
<p id="status" style="color:var(--success);margin-top:8px"></p>
<script>
  window.app.subscribe("responses:count", {}, ({ total }) => {
    document.getElementById("count").textContent = \`\${total} response(s) submitted\`;
  });
  document.getElementById("form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const fd = new FormData(e.target);
    await window.app.mutation("responses:submit", {
      title: String(fd.get("title")),
      rating: Number(fd.get("rating")),
      comment: String(fd.get("comment") || ""),
    });
    e.target.reset();
    document.getElementById("status").textContent = "Thanks! Response recorded.";
  });
</script>
`;
    fs.writeFileSync(path.join(rootDir, "ui", "main.html"), uiHtml, "utf8");
  }

  const agentsMd = `# Draftet App Guidelines

- **Server functions** live in \`functions/\` and must explicitly declare visibility using one of the 6 helpers:
  - \`publicQuery\` / \`publicMutation\` — callable everywhere (external OAuth clients, in-workspace app UIs, other functions, and server keys).
  - \`appQuery\` / \`appMutation\` — callable only from in-workspace app UIs/embeds, other functions, and server keys (blocked for external OAuth clients).
  - \`internalQuery\` / \`internalMutation\` — callable only from other functions (\`ctx.runQuery\` / \`ctx.runMutation\`) and full-access server keys (blocked from UIs and OAuth clients).
  - Handlers receive \`ctx.db\`, \`ctx.auth\` (\`{ id, name, email, canEdit, canManage, groups: [{ id, name }] }\` for signed-in users, or \`null\` for \`DRAFTET_SERVER_KEY\` / \`draftet-app call\`), and \`ctx.runQuery\` / \`ctx.runMutation\`. Only require \`if (!ctx.auth) throw\` on user-scoped endpoints—admin/seed endpoints called via server key run with \`ctx.auth === null\`.
  - Files in \`functions/\` are namespaced by relative file path: e.g. \`functions/tasks.ts\` exporting \`list\` is called as \`"tasks:list"\` (or \`api.tasks.list\` / \`publicApi.tasks.list\` / \`internal.tasks.list\` from \`.draftet/api\`). Files/folders starting with \`_\` (e.g. \`functions/_helpers.ts\`) are skipped as function entrypoints and can hold shared helpers.
  - Generated types and runtime refs are in \`.draftet/dataModel.d.ts\`, \`.draftet/api.d.ts\`, \`.draftet/api.js\`, \`.draftet/schema.d.ts\`, and \`.draftet/react.d.ts\`.
- **Zero-config project layout:**
  - \`.env.local\` (gitignored) stores \`DRAFTET_URL\`, \`DRAFTET_APP_ID\`, \`DRAFTET_DEPLOY_KEY\`, optional \`DRAFTET_WEB_URL\`, and optional \`DRAFTET_SERVER_KEY\`.
  - \`schema.ts\` (or \`functions/schema.ts\`) declares owned tables via \`defineTable(fields, { name?, pagesEnabled? }).index(...)\` (including same-schema \`f.relation("otherAlias")\`) and read-only linked workspace tables via \`externalTable(tableId)\`, exported with \`export default defineSchema({ ... })\`.
  - App-owned tables are owned exclusively by code and locked in the table UI. Set \`pagesEnabled: false\` on owned tables that don't need per-row pages (e.g. logs, events, form responses). Destructive removals/type changes (or disabling pages when row pages have content) are rejected unless you deploy with \`--allow-destructive\`.
  - External tables (\`externalTable(tableId)\`) are schema-read-only. \`draftet-app deploy\` downloads their latest schemas & indexes, type-checks \`schema.ts\`, \`functions/\`, and \`ui/\`, and sends each external table's \`schemaHash\` so drifted schemas are rejected.
  - \`ui/\` (optional) auto-discovers top-level \`.html\` / \`.ts\` / \`.tsx\` entries (e.g. \`ui/main.tsx\` -> \`"main"\`; subfolders like \`ui/components/\` are ignored as entries and can hold shared components). Add an optional \`draftet.config.json\` only if you need to override default directory paths.
- **UI entries & React hooks (\`@draftet/app/react\`):**
  - UIs run in a sandboxed zero-network frame (\`default-src 'none'\`; \`window.confirm\`/\`alert\`/\`prompt\` are blocked—use inline confirm UI); bundle all deps locally with \`esbuild\` (minified production builds, no CDN URLs).
  - In TSX entries, import \`{ useQuery, useMutation, useUser, useProps, useTheme, openRow }\` from \`"@draftet/app/react"\` and typed refs from \`"../.draftet/api"\` (args and return types are inferred automatically from \`functions/\`).
  - In plain HTML/JS entries, use \`window.app.subscribe\`, \`window.app.query\`, \`window.app.mutation\`, \`window.app.user\`, \`window.app.props\`, \`window.app.theme\`, \`window.app.onThemeChange\`, and \`window.app.openRow(id)\`.
- **Stay native to Draftet — write minimal CSS:**
  - Leave \`html\`/\`body\` transparent (no page background, outer border, or \`vh\` heights — the frame auto-sizes to its content).
  - Plain HTML (\`h1\`–\`h3\`, \`button\`, \`button[type="submit"]\`, \`input\`, \`select\`, \`textarea\`, \`table\`, \`code\`, \`pre\`) is already styled to match Draftet's active light/dark theme.
  - Built-in primitives: \`button[data-variant="primary"|"secondary"|"ghost"|"danger"]\`, \`data-card\`, \`data-tabs\` (active tab uses \`aria-selected="true"\`), and \`data-badge data-tone="gray|brown|orange|yellow|green|blue|purple|pink|red"\`.
  - Never hardcode colors. Use CSS variables: \`--foreground\`, \`--muted-foreground\`, \`--card\`, \`--muted\`, \`--hover\`, \`--border\`, \`--border-faint\`, \`--primary\`, \`--primary-foreground\`, \`--accent\`, \`--destructive\`, \`--success\`, \`--warning\`, \`--shadow-sm\`, \`--shadow-md\`, \`--radius\`.
- **CLI workflow (all commands accept \`--dir <path>\` and \`--json\`):**
  - \`npx @draftet/app login --url <url>\` — sign in once per workspace (stored in \`~/.config/draftet-app/auth.json\`).
  - \`npx @draftet/app check --json\` — validate schema, typecheck \`schema.ts\` + \`functions/\` + \`ui/\`, and bundle UI locally.
  - \`npx @draftet/app preview [--entry main] [--props '{"tab":"plan"}']\` — preview UI entries locally with light/dark, width, and props controls.
  - \`npx @draftet/app tables --json\` / \`npx @draftet/app tables share <tableId> --access read|write --json\` — inspect and share workspace tables with this app.
  - \`npx @draftet/app deploy --json\` — deploy changes (or \`npx @draftet/app dev\` to watch & sync on save).
  - \`npx @draftet/app call tasks:list '{}' --json\` — smoke-test a deployed function (uses CLI login or \`DRAFTET_SERVER_KEY\`).
`;

  fs.writeFileSync(path.join(rootDir, "AGENTS.md"), agentsMd, "utf8");
  fs.writeFileSync(path.join(rootDir, ".gitignore"), ".env.local\n.draftet/\nnode_modules/\n", "utf8");

  const initialFunctions = discoverLocalFunctions(rootDir, "functions") ?? [];
  writeCodegen(
    rootDir,
    { appId, name: template, uiEntries: ["main"], tables: [], functions: initialFunctions },
    { functionsPath: "functions" },
  );
  const result = {
    ok: true,
    appId,
    url,
    ...(workspaceId ? { workspaceId } : {}),
    template,
    rootDir,
    envPreserved,
    uiEntry: isReact ? "ui/main.tsx" : "ui/main.html",
    functions: initialFunctions,
    ...(existingDeployments ? { existingDeployments } : {}),
  };
  if (!quiet) {
    let msg = `Initialized n app (${template}) in ${rootDir}${envPreserved ? " (preserved existing .env.local)" : ""}`;
    if (existingDeployments && existingDeployments > 0) {
      msg += `\nWarning: app ${appId} already has ${existingDeployments} deployment(s) on the server. Deploying these starter files will replace the live functions and UI. Use \`draftet-app link --app ${appId}\` if you already have code for this app.`;
    }
    outputResult(json, result, msg);
  }
  return result;
}

function externalTableIdsOf(tables) {
  if (!Array.isArray(tables)) return [];
  return tables
    .filter((t) => t && typeof t.tableId === "string" && t.tableId.trim() !== "")
    .map((t) => t.tableId.trim());
}

function withLocalFunctions(rootDir, config, schema) {
  if (config.clearFunctions || !config.functions) return schema;
  const local = discoverLocalFunctions(rootDir, config.functions);
  if (!local || local.length === 0) return schema;
  return { ...schema, functions: local };
}

async function runLogin({ url, label, noOpen = false, json = false } = {}) {
  const targetUrl = normalizeServerUrl(url || process.env.DRAFTET_URL || "");
  if (!targetUrl) {
    throw new Error("Usage: draftet-app login --url <serverUrl> [--label <name>] [--no-open] [--json]");
  }
  const sessionLabel = String(label || `draftet-app on ${os.hostname()}`).trim();
  const api = createCliApi({ url: targetUrl });
  const device = await api.createDeviceCode(sessionLabel);
  const approveUrl = `${targetUrl}${device.verificationPath || `/cli/auth?code=${encodeURIComponent(device.userCode)}`}`;

  const notice = `Open ${approveUrl}\nand confirm code: ${device.userCode}\nWaiting for approval…`;
  if (json) {
    console.error(notice);
  } else {
    console.log(notice);
    if (!noOpen) tryOpenBrowser(approveUrl);
  }

  const intervalMs = Math.max(1000, Number(device.interval || 2) * 1000);
  const deadline = Date.now() + Number(device.expiresIn || 900) * 1000;

  while (Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, intervalMs));
    const poll = await api.pollDeviceToken(device.deviceCode);
    if (poll.status === "pending") continue;
    if (poll.status === "denied") {
      throw new Error(poll.error || "Login request was denied.");
    }
    if (poll.status === "expired") {
      throw new Error(poll.error || "Login code expired. Run `draftet-app login` again.");
    }
    if (poll.status === "approved" && poll.token) {
      const saved = saveProfile({
        url: targetUrl,
        workspaceId: poll.workspace.id,
        workspaceName: poll.workspace.name,
        workspaceSlug: poll.workspace.slug,
        userId: poll.user.id,
        userName: poll.user.name,
        userEmail: poll.user.email,
        token: poll.token,
        tokenId: poll.tokenId,
        tokenPrefix: poll.tokenPrefix,
        label: poll.label || sessionLabel,
      });
      outputResult(
        json,
        {
          ok: true,
          profileKey: saved.key,
          url: saved.url,
          workspace: poll.workspace,
          user: poll.user,
          canManageApps: Boolean(poll.canManageApps),
          tokenPrefix: saved.tokenPrefix,
        },
        `Logged in to ${poll.workspace.name} (${poll.workspace.slug}) at ${saved.url} as ${poll.user.email}${poll.canManageApps ? "" : " (note: missing manage_apps permission)"}`,
      );
      return saved;
    }
  }
  throw new Error("Timed out waiting for login approval. Run `draftet-app login` again.");
}

async function runLogout({ workspace, url, all = false, json = false } = {}) {
  if (all) {
    const profiles = listProfiles();
    for (const p of profiles) {
      try {
        await createCliApi({ url: p.url, token: p.token }).logout();
      } catch {
        // Best-effort remote revoke.
      }
    }
    clearAuthStore();
    outputResult(json, { ok: true, removed: profiles.length }, `Logged out from ${profiles.length} workspace(s).`);
    return;
  }
  const profile = resolveProfile({ url, workspace });
  try {
    await createCliApi({ url: profile.url, token: profile.token }).logout();
  } catch {
    // Token may already be revoked or server unreachable; still clear local profile.
  }
  removeProfile(profile.key);
  outputResult(
    json,
    { ok: true, removed: profile.key, workspace: profile.workspaceSlug || profile.workspaceName, url: profile.url },
    `Logged out from ${profile.workspaceName} (${profile.url}).`,
  );
}

async function runWhoami(rootDir, { workspace, url, json = false } = {}) {
  let effectiveUrl = url;
  let effectiveWorkspaceId;
  if (!effectiveUrl && !workspace) {
    const localCfg = await loadConfig(rootDir, { requireRemote: false, loadSchema: false }).catch(() => null);
    if (localCfg?.url) effectiveUrl = localCfg.url;
    if (localCfg?.workspaceId) effectiveWorkspaceId = localCfg.workspaceId;
  }
  const profile = resolveProfile({ url: effectiveUrl, workspaceId: effectiveWorkspaceId, workspace });
  const api = createCliApi({ url: profile.url, token: profile.token });
  const info = await api.whoami();
  outputResult(
    json,
    { ok: true, url: profile.url, profileKey: profile.key, ...info },
    `${info.user.name || info.user.email} <${info.user.email}>\nWorkspace: ${info.workspace.name} (${info.workspace.slug}, ${info.workspace.id})\nServer:    ${profile.url}\nSession:   ${info.token.label} (${info.token.prefix}…)\nApps:      ${info.canManageApps ? "can manage apps" : "read-only (no manage_apps)"}`,
  );
  return info;
}

function runWorkspaces(subcommand, target, { url, json = false } = {}) {
  if (subcommand === "use") {
    if (!target) throw new Error("Usage: draftet-app workspaces use <workspaceSlug|workspaceId> [--url <serverUrl>]");
    const chosen = setDefaultProfile(target, { url });
    outputResult(
      json,
      { ok: true, default: chosen.key, workspace: chosen.workspaceSlug || chosen.workspaceName, url: chosen.url },
      `Default workspace set to ${chosen.workspaceName} (${chosen.workspaceSlug}) at ${chosen.url}`,
    );
    return;
  }
  const profiles = listProfiles();
  const safe = profiles.map((p) => ({
    key: p.key,
    isDefault: p.isDefault,
    url: p.url,
    workspaceId: p.workspaceId,
    workspaceName: p.workspaceName,
    workspaceSlug: p.workspaceSlug,
    userEmail: p.userEmail,
    tokenPrefix: p.tokenPrefix,
  }));
  const text =
    safe.length === 0
      ? "No CLI logins stored. Run `draftet-app login --url <serverUrl>`."
      : safe
          .map(
            (p) =>
              `${p.isDefault ? "*" : " "} ${p.workspaceSlug || p.workspaceName} (${p.workspaceName}) — ${p.userEmail} @ ${p.url}`,
          )
          .join("\n");
  outputResult(json, { ok: true, workspaces: safe }, text);
}

async function runListApps({ workspace, url, json = false } = {}) {
  const profile = resolveProfile({ url, workspace });
  const api = createCliApi({ url: profile.url, token: profile.token });
  const { apps } = await api.listApps();
  const text =
    apps.length === 0
      ? `No apps found in ${profile.workspaceName}. Create one with \`draftet-app create "<name>"\`.`
      : apps
          .map(
            (a) =>
              `${a.id}  ${a.icon ? `${a.icon} ` : ""}${a.name}  [${a.spaceName || a.spaceKind}]  ${a.liveVersion ? `v${a.liveVersion}` : "undeployed"}${a.canEdit ? "" : " (read-only)"}`,
          )
          .join("\n");
  outputResult(json, { ok: true, workspace: profile.workspaceSlug, url: profile.url, apps }, text);
  return apps;
}

async function runCreate(
  rootDir,
  name,
  { workspace, url, space, spaceId, icon, template = "react", force = false, json = false } = {},
) {
  if (!name || !String(name).trim()) {
    throw new Error(
      "Usage: draftet-app create <name> [--space <name|private>] [--icon <emoji>] [--template react|survey|portal] [--workspace <slug>] [--url <url>] [--dir <path>] [--json]",
    );
  }
  const profile = resolveProfile({ url, workspace });
  const api = createCliApi({ url: profile.url, token: profile.token });
  const { app } = await api.createApp({
    name: String(name).trim(),
    ...(space ? { space: String(space) } : {}),
    ...(spaceId ? { spaceId: String(spaceId) } : {}),
    ...(icon ? { icon: String(icon) } : {}),
  });
  const scaffolded = scaffold(rootDir, {
    appId: app.id,
    url: profile.url,
    workspaceId: profile.workspaceId,
    template,
    json,
    force,
    quiet: true,
  });
  const appUrl = `${profile.url}/p/${app.id}`;
  outputResult(
    json,
    {
      ok: true,
      app: { ...app, url: appUrl },
      workspace: { id: profile.workspaceId, name: profile.workspaceName, slug: profile.workspaceSlug },
      ...scaffolded,
    },
    `Created app "${app.name}" (${app.id}) in ${profile.workspaceName} / ${app.spaceName}\nScaffolded (${template}) in ${rootDir}\nURL: ${appUrl}\nNext: npx @draftet/app check && npx @draftet/app deploy`,
  );
  return app;
}

async function runLink(rootDir, { appId, workspace, url, json = false } = {}) {
  const profile = resolveProfile({ url, workspace });
  const api = createCliApi({ url: profile.url, token: profile.token });
  const { apps } = await api.listApps();
  const editable = apps.filter((a) => a.canEdit);

  let chosen = null;
  if (appId) {
    chosen = apps.find((a) => a.id === appId || a.name.toLowerCase() === String(appId).toLowerCase());
    if (!chosen) {
      throw new Error(`App "${appId}" not found in ${profile.workspaceName}. Run \`draftet-app apps\` to list apps.`);
    }
  } else if (process.stdin.isTTY && !json && editable.length > 0) {
    console.log(`Apps in ${profile.workspaceName} (${profile.url}):`);
    editable.forEach((a, i) => {
      console.log(`  ${i + 1}. ${a.name} (${a.id}) [${a.spaceName || a.spaceKind}]`);
    });
    const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
    try {
      const answer = (await rl.question("Select an app number: ")).trim();
      const idx = Number(answer) - 1;
      if (!Number.isInteger(idx) || idx < 0 || idx >= editable.length) {
        throw new Error("Invalid selection.");
      }
      chosen = editable[idx];
    } finally {
      rl.close();
    }
  } else {
    const list = editable.map((a) => `${a.name} (${a.id})`).join(", ");
    throw new Error(
      editable.length === 0
        ? `No editable apps in ${profile.workspaceName}. Create one with \`draftet-app create "<name>"\`.`
        : `Pass --app <appId> to link non-interactively. Editable apps: ${list}`,
    );
  }

  const envPath = upsertEnvLocal(rootDir, {
    DRAFTET_URL: profile.url,
    DRAFTET_WORKSPACE_ID: profile.workspaceId,
    DRAFTET_APP_ID: chosen.id,
  });

  outputResult(
    json,
    {
      ok: true,
      app: chosen,
      workspaceId: profile.workspaceId,
      url: profile.url,
      envPath,
    },
    `Linked ${rootDir} to "${chosen.name}" (${chosen.id}) in ${profile.workspaceName} (${envPath}). Existing code was not modified.`,
  );
  return chosen;
}

async function runTables(rootDir, subcommand, tableIdArg, { access = "write", workspace, json = false } = {}) {
  const config = await loadConfig(rootDir, { loadSchema: false });
  const profile = resolveProfile({
    url: config.url,
    workspaceId: config.workspaceId,
    workspace,
  });
  const api = createCliApi({ url: profile.url, token: profile.token });

  if (subcommand === "share") {
    if (!tableIdArg) {
      throw new Error("Usage: draftet-app tables share <tableId> [--access read|write] [--dir <path>] [--json]");
    }
    const level = access === "read" ? "read" : "write";
    const result = await api.shareTable(config.appId, tableIdArg, level);
    const { tables } = await api.listShareableTables(config.appId);
    const matched = tables.find((t) => t.tableId === tableIdArg);
    const alias = slugifyAlias(matched?.name || "table");
    const snippet = `${alias}: externalTable("${tableIdArg}"),`;
    outputResult(
      json,
      { ok: true, ...result, name: matched?.name ?? null, snippet },
      `Shared table ${matched ? `"${matched.name}" (${tableIdArg})` : tableIdArg} with app (${level}).\nAdd to schema.ts:\n  ${snippet}`,
    );
    return result;
  }

  const data = await api.listShareableTables(config.appId);
  const lines = data.tables.map((t) => {
    const status = t.hasAppAccess
      ? "read & write"
      : t.hasReadAccess
        ? "read-only"
        : t.ownedByOtherApp
          ? "not shared (app-owned)"
          : "not shared";
    return `${t.tableId}  ${t.name}${t.parentName ? ` (${t.parentName})` : ""}  [${status}]`;
  });
  outputResult(
    json,
    { ok: true, appId: config.appId, ...data },
    lines.length === 0 ? "No shareable workspace tables found." : lines.join("\n"),
  );
  return data;
}

async function runCodegen(rootDir, { workspace, json = false } = {}) {
  const config = await loadConfig(rootDir);
  const { token } = resolveDeployToken(config, { workspace });
  const api = createDeployApi({ url: config.url, appId: config.appId, token });
  const remoteSchema = await api.fetchSchema(externalTableIdsOf(config.tables));
  const { mergedSchema } = prepareTablesForDeploy(remoteSchema, config.tables);
  const finalSchema = withLocalFunctions(rootDir, config, mergedSchema);
  const outDir = writeCodegen(rootDir, finalSchema, { functionsPath: config.functions });
  outputResult(
    json,
    {
      ok: true,
      outDir,
      appId: config.appId,
      tables: (finalSchema.tables ?? []).map((t) => ({ alias: t.alias, name: t.name, owned: Boolean(t.owned) })),
      functions: finalSchema.functions ?? [],
      uiEntries: Object.keys(config.ui ?? {}),
    },
    `Generated TypeScript definitions in ${outDir}`,
  );
  return finalSchema;
}

async function runCheck(rootDir, { skipTypecheck = false, workspace, json = false } = {}) {
  const config = await loadConfig(rootDir, { requireRemote: false });
  const extIds = externalTableIdsOf(config.tables);
  let baseRemote = { appId: config.appId || "local", name: "local", tables: [], functions: [], uiEntries: Object.keys(config.ui ?? {}) };
  if (extIds.length > 0 && config.url && config.appId) {
    let token = config.deployKey || null;
    if (!token) {
      const profile = resolveProfile({
        url: config.url,
        workspaceId: config.workspaceId,
        workspace,
        required: false,
      });
      token = profile?.token ?? null;
    }
    if (token) {
      const api = createDeployApi({ url: config.url, appId: config.appId, token });
      baseRemote = await api.fetchSchema(extIds);
    }
  }
  const { mergedSchema } = prepareTablesForDeploy(baseRemote, config.tables);
  const localSchema = withLocalFunctions(rootDir, config, {
    ...mergedSchema,
    uiEntries: Object.keys(config.ui ?? {}),
  });
  writeCodegen(rootDir, localSchema, { functionsPath: config.functions });

  const functionsBundle = config.clearFunctions
    ? ""
    : await bundleFunctions(rootDir, config.functions, { required: config.functionsExplicit });

  let typecheckStats = { checked: 0, uiChecked: 0, skipped: true };
  if (!skipTypecheck && ((config.functions && functionsBundle !== undefined) || config.schemaFile)) {
    typecheckStats = typecheckFunctions(rootDir, config.functions, {
      schemaFile: config.schemaFile,
      uiDir: "ui",
    });
  }

  const ui = await bundleUiEntries(rootDir, config.ui);
  const uiSizes = Object.fromEntries(Object.entries(ui).map(([k, v]) => [k, Buffer.byteLength(v, "utf8")]));
  const functionsBytes = typeof functionsBundle === "string" ? Buffer.byteLength(functionsBundle, "utf8") : 0;

  const summary = {
    ok: true,
    tables: (localSchema.tables ?? []).map((t) => ({ alias: t.alias, name: t.name, owned: Boolean(t.owned) })),
    functions: localSchema.functions ?? [],
    functionsBytes,
    uiEntries: Object.keys(ui),
    uiSizes,
    typechecked: !skipTypecheck,
    filesChecked: typecheckStats.checked,
    uiFilesChecked: typecheckStats.uiChecked,
  };
  outputResult(
    json,
    summary,
    `Check passed (${summary.functions.length} function(s), ${summary.uiEntries.length} UI entry(ies), ${summary.tables.length} table(s))`,
  );
  return summary;
}

async function runCall(rootDir, fnName, rawArgs, { kind, key, workspace, json = false } = {}) {
  if (!fnName) {
    throw new Error("Usage: draftet-app call <functionName> [argsJson] [--kind query|mutation|action] [--key dk_server_...] [--json]");
  }
  const config = await loadConfig(rootDir, { loadSchema: false });
  const resolvedAuth = resolveCallToken(config, { key, workspace });
  let parsedArgs = {};
  if (rawArgs !== undefined && rawArgs !== "") {
    try {
      parsedArgs = JSON.parse(rawArgs);
    } catch (err) {
      throw new Error(`Invalid JSON args: ${err instanceof Error ? err.message : String(err)}`);
    }
  }
  let resolvedKind = kind;
  if (!resolvedKind) {
    const localFns = discoverLocalFunctions(rootDir, config.functions) ?? [];
    const match = localFns.find((f) => f.name === fnName);
    resolvedKind = match?.kind ?? "query";
  }
  if (resolvedKind !== "query" && resolvedKind !== "mutation" && resolvedKind !== "action") {
    throw new Error(`Invalid --kind "${resolvedKind}": expected "query", "mutation", or "action".`);
  }
  const client =
    resolvedAuth.kind === "server"
      ? createServerClient({ url: config.url, appId: config.appId, key: resolvedAuth.token })
      : createClient({ url: config.url, appId: config.appId, accessToken: resolvedAuth.token });
  const result =
    resolvedKind === "mutation"
      ? await client.mutation(fnName, parsedArgs)
      : resolvedKind === "action"
        ? await client.action(fnName, parsedArgs)
        : await client.query(fnName, parsedArgs);
  outputResult(
    json,
    { ok: true, function: fnName, kind: resolvedKind, result },
    JSON.stringify(result, null, 2),
  );
  return result;
}

async function waitForDeployment(api, deploymentId, version) {
  while (true) {
    await new Promise((resolve) => setTimeout(resolve, 1000));
    const { deployment: current } = await api.getDeployment(deploymentId);
    if (!current) {
      throw new Error(`Deployment v${version} (${deploymentId}) no longer exists`);
    }
    if (current.status === "pending") continue;
    if (current.status === "active") return current;
    if (current.status === "superseded") {
      console.log(`Deployment v${version} was superseded by a newer deployment.`);
      return current;
    }
    throw new Error(`Deployment v${version} failed during activation: ${current.error || "unknown error"}`);
  }
}

async function runDeploy(
  rootDir,
  { note, allowDestructive = false, skipTypecheck = false, noWait = false, workspace, json = false } = {},
) {
  const config = await loadConfig(rootDir);
  const { token } = resolveDeployToken(config, { workspace });
  const api = createDeployApi({ url: config.url, appId: config.appId, token });

  // 1. Download live external schemas (UI-owned or owned by another app) and merge with local owned schema.
  const remoteSchema = await api.fetchSchema(externalTableIdsOf(config.tables));
  const { mergedSchema, deployTables } = prepareTablesForDeploy(remoteSchema, config.tables);
  writeCodegen(rootDir, withLocalFunctions(rootDir, config, mergedSchema), { functionsPath: config.functions });

  // 2. Bundle functions first so missing configured paths fail loudly before typecheck/deploy.
  const functions = config.clearFunctions
    ? ""
    : await bundleFunctions(rootDir, config.functions, { required: config.functionsExplicit });

  // 3. Type-check schema.ts, functions/, and ui/ against freshly downloaded external schemas + target owned schema.
  if (!skipTypecheck && ((config.functions && functions !== undefined) || config.schemaFile)) {
    typecheckFunctions(rootDir, config.functions, { schemaFile: config.schemaFile, uiDir: "ui" });
  }

  // 4. Bundle UI & deploy (including external `schemaHash` values for server-side drift detection).
  const ui = await bundleUiEntries(rootDir, config.ui);

  const payload = {
    ...(functions !== undefined ? { functions } : {}),
    ui,
    ...(deployTables !== undefined ? { tables: deployTables } : {}),
    ...(allowDestructive ? { allowDestructive: true } : {}),
    ...(note ? { note } : {}),
  };

  const result = await api.deploy(payload);
  const appUrl = `${config.webUrl || config.url}/p/${config.appId}`;

  if (result.deployment.status === "pending") {
    const count = result.deployment.pendingIndexCount || 1;
    if (!json) {
      console.log(
        `Deployment v${result.deployment.version} queued (building ${count} index(es) on server — previous version remains live)…`,
      );
    }
    if (noWait) {
      outputResult(
        json,
        {
          ok: true,
          appId: config.appId,
          url: appUrl,
          deployment: result.deployment,
          uiEntries: Object.keys(ui),
        },
        "Continuing in background on server (--no-wait).",
      );
      return result;
    }
    const final = await waitForDeployment(api, result.deployment.id, result.deployment.version);
    let finalSchema = result.schema;
    if (final.status === "active") {
      finalSchema = await api.fetchSchema(externalTableIdsOf(config.tables));
      writeCodegen(rootDir, finalSchema, { functionsPath: config.functions });
    }
    outputResult(
      json,
      {
        ok: true,
        appId: config.appId,
        url: appUrl,
        deployment: final,
        functions: finalSchema?.functions ?? [],
        uiEntries: Object.keys(ui),
      },
      `Deployment v${result.deployment.version} is now ${final.status} — updated .draftet/*.d.ts`,
    );
    return { ...result, deployment: final };
  }

  writeCodegen(rootDir, result.schema, { functionsPath: config.functions });
  outputResult(
    json,
    {
      ok: true,
      appId: config.appId,
      url: appUrl,
      deployment: result.deployment,
      functions: result.schema?.functions ?? [],
      uiEntries: Object.keys(ui),
    },
    `Deployed v${result.deployment.version} (${result.schema.functions.length} function(s), ${Object.keys(ui).length} UI entry(ies)) — updated .draftet/*.d.ts`,
  );
  return result;
}

async function main() {
  const [command, ...rest] = process.argv.slice(2);
  const { flags, positional } = parseFlags(rest);
  const json = Boolean(flags.json);
  const rootDir = path.resolve(flags.dir ? String(flags.dir) : process.cwd());

  switch (command) {
    case "login": {
      await runLogin({
        url: typeof flags.url === "string" ? flags.url : positional[0],
        label: typeof flags.label === "string" ? flags.label : undefined,
        noOpen: Boolean(flags["no-open"] || flags.noOpen),
        json,
      });
      break;
    }

    case "logout": {
      await runLogout({
        workspace: typeof flags.workspace === "string" ? flags.workspace : undefined,
        url: typeof flags.url === "string" ? flags.url : undefined,
        all: Boolean(flags.all),
        json,
      });
      break;
    }

    case "whoami": {
      await runWhoami(rootDir, {
        workspace: typeof flags.workspace === "string" ? flags.workspace : undefined,
        url: typeof flags.url === "string" ? flags.url : undefined,
        json,
      });
      break;
    }

    case "workspaces": {
      runWorkspaces(positional[0], positional[1], {
        url: typeof flags.url === "string" ? flags.url : undefined,
        json,
      });
      break;
    }

    case "apps": {
      await runListApps({
        workspace: typeof flags.workspace === "string" ? flags.workspace : undefined,
        url: typeof flags.url === "string" ? flags.url : undefined,
        json,
      });
      break;
    }

    case "create": {
      const name = typeof flags.name === "string" ? flags.name : positional.join(" ").trim();
      await runCreate(rootDir, name, {
        workspace: typeof flags.workspace === "string" ? flags.workspace : undefined,
        url: typeof flags.url === "string" ? flags.url : undefined,
        space: typeof flags.space === "string" ? flags.space : undefined,
        spaceId: typeof flags.spaceId === "string" ? flags.spaceId : undefined,
        icon: typeof flags.icon === "string" ? flags.icon : undefined,
        template: String(flags.template || "react"),
        force: Boolean(flags.force),
        json,
      });
      break;
    }

    case "link": {
      await runLink(rootDir, {
        appId: typeof flags.app === "string" ? flags.app : typeof flags.appId === "string" ? flags.appId : positional[0],
        workspace: typeof flags.workspace === "string" ? flags.workspace : undefined,
        url: typeof flags.url === "string" ? flags.url : undefined,
        json,
      });
      break;
    }

    case "tables": {
      const sub = positional[0] === "share" ? "share" : "list";
      const tableIdArg = sub === "share" ? positional[1] : undefined;
      await runTables(rootDir, sub, tableIdArg, {
        access: typeof flags.access === "string" ? flags.access : "write",
        workspace: typeof flags.workspace === "string" ? flags.workspace : undefined,
        json,
      });
      break;
    }

    case "init": {
      const appId = String(flags.app || flags.appId || "").trim();
      const url = String(flags.url || "http://localhost:4000").replace(/\/+$/, "");
      if (!appId) {
        throw new Error(
          "Usage: draftet-app init --app <appId> --url <serverUrl> [--workspace <workspaceId>] [--key <dk_deploy_...>] [--template react|survey|portal] [--dir <path>] [--force] [--json]",
        );
      }
      let workspaceId = typeof flags.workspace === "string" ? flags.workspace.trim() : "";
      let existingDeployments = null;
      const profile = resolveProfile({
        url,
        workspace: workspaceId || undefined,
        required: false,
      });
      if (profile) {
        if (!workspaceId) workspaceId = profile.workspaceId;
        try {
          const deps = await createDeployApi({ url, appId, token: profile.token }).listDeployments();
          existingDeployments = Array.isArray(deps?.deployments) ? deps.deployments.length : null;
        } catch {
          // Best-effort check when server is reachable.
        }
      }
      scaffold(rootDir, {
        appId,
        url,
        workspaceId,
        deployKey: typeof flags.key === "string" ? flags.key.trim() : "",
        template: String(flags.template || "survey"),
        json,
        force: Boolean(flags.force),
        existingDeployments,
      });
      break;
    }

    case "codegen": {
      await runCodegen(rootDir, {
        workspace: typeof flags.workspace === "string" ? flags.workspace : undefined,
        json,
      });
      break;
    }

    case "check": {
      await runCheck(rootDir, {
        skipTypecheck: Boolean(flags["no-typecheck"] || flags.skipTypecheck),
        workspace: typeof flags.workspace === "string" ? flags.workspace : undefined,
        json,
      });
      break;
    }

    case "call": {
      await runCall(rootDir, positional[0], positional[1], {
        kind: typeof flags.kind === "string" ? flags.kind : undefined,
        key: typeof flags.key === "string" ? flags.key : undefined,
        workspace: typeof flags.workspace === "string" ? flags.workspace : undefined,
        json,
      });
      break;
    }

    case "preview": {
      const port = flags.port !== undefined ? Number(flags.port) : 4321;
      const host = typeof flags.host === "string" ? flags.host : "127.0.0.1";
      const entry = typeof flags.entry === "string" ? flags.entry : undefined;
      let props = {};
      if (typeof flags.props === "string" && flags.props.trim()) {
        try {
          props = JSON.parse(flags.props);
        } catch (err) {
          throw new Error(`Invalid --props JSON: ${err instanceof Error ? err.message : String(err)}`);
        }
      }
      const started = await startPreviewServer({ rootDir, entry, props, port, host });
      outputResult(
        json,
        {
          ok: true,
          url: started.url,
          entries: started.entries,
          activeEntry: started.activeEntry,
          hasLiveBackend: started.hasLiveBackend,
        },
        `draftet-app preview listening at ${started.url} (entries: ${started.entries.join(", ")}; Ctrl+C to stop)`,
      );
      break;
    }

    case "deploy": {
      await runDeploy(rootDir, {
        note: typeof flags.note === "string" ? flags.note : undefined,
        allowDestructive: Boolean(flags["allow-destructive"] || flags.allowDestructive),
        skipTypecheck: Boolean(flags["no-typecheck"] || flags.skipTypecheck),
        noWait: Boolean(flags["no-wait"] || flags.noWait),
        workspace: typeof flags.workspace === "string" ? flags.workspace : undefined,
        json,
      });
      break;
    }

    case "dev": {
      const deployOpts = {
        note: "dev sync",
        allowDestructive: Boolean(flags["allow-destructive"] || flags.allowDestructive),
        skipTypecheck: Boolean(flags["no-typecheck"] || flags.skipTypecheck),
        noWait: Boolean(flags["no-wait"] || flags.noWait),
        workspace: typeof flags.workspace === "string" ? flags.workspace : undefined,
        json,
      };
      await runDeploy(rootDir, deployOpts);
      if (!json) console.log("Watching for changes… (Ctrl+C to stop)");
      let timer = null;
      const trigger = () => {
        clearTimeout(timer);
        timer = setTimeout(() => {
          runDeploy(rootDir, deployOpts).catch((err) => console.error(`Deploy error: ${err.message}`));
        }, 150);
      };
      const watchPaths = [rootDir];
      for (const target of watchPaths) {
        fs.watch(target, { recursive: true }, (_event, filename) => {
          if (!filename) return;
          if (filename.startsWith(".draftet") || filename.startsWith("node_modules") || filename.startsWith(".git")) return;
          trigger();
        });
      }
      break;
    }

    default:
      console.log(`draftet-app CLI — Git & TypeScript deployment for Draftet Apps

Commands (all accept --dir <path> and --json):
  draftet-app login --url <url> [--label <name>] [--no-open]
                                         Sign in to a workspace (device flow, stored in ~/.config/draftet-app/auth.json)
  draftet-app logout [--workspace <slug>] [--all]
                                         Revoke and remove a workspace CLI login
  draftet-app whoami [--workspace <slug>]      Show the active CLI user and workspace
  draftet-app workspaces [use <slug>]          List logged-in workspaces or set the default
  draftet-app apps [--workspace <slug>]        List apps in the workspace
  draftet-app create <name> [--space <name>] [--icon <emoji>] [--template react|survey|portal]
                                         Create a new app on the server and scaffold locally
  draftet-app link [--app <appId>]             Link an existing directory to an app without touching code
  draftet-app init --app <appId> --url <url> [--template react|survey|portal] [--force]
                                         Scaffold starter files for an existing app
  draftet-app tables [list | share <tableId> --access read|write]
                                         List workspace tables or share one with this app
  draftet-app codegen                          Pull bound table schemas into .draftet/*.d.ts
  draftet-app check [--no-typecheck]           Validate schema, typecheck functions & ui/, and bundle locally
  draftet-app preview [--entry main] [--props '{}'] [--port 4321]
                                         Preview bundled UI entries locally in Draftet's theme sandbox
  draftet-app call <fn> [argsJson] [--kind query|mutation|action] [--key dk_server_...]
                                         Invoke a deployed function (uses CLI login or DRAFTET_SERVER_KEY)
  draftet-app dev                              Watch, typecheck, bundle, deploy on save, and refresh types
  draftet-app deploy [--note] [--allow-destructive] [--no-typecheck] [--no-wait]
                                         Download external schemas, typecheck, bundle, and deploy
`);
      process.exit(command ? 1 : 0);
  }
}

main().catch((err) => {
  const message = err instanceof Error ? err.message : String(err);
  if (process.argv.includes("--json")) {
    console.log(JSON.stringify({ ok: false, error: message }));
  } else {
    console.error(message);
  }
  process.exit(1);
});
