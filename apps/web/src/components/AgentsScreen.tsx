import React from "react";
import type { StoredBlock } from "db-js";
import { loadAgents, sortedSessions, useAgentStore } from "../agentStore";
import { useAppStore } from "../appStore";
import {
  agentService,
  errorMessage,
  pageService,
  permissionService,
  tableService,
  type Agent,
  type AgentAccessMode,
  type AgentAccessSummary,
  type AgentConnection,
  type AgentSession,
  type AgentTrigger,
  type AgentTriggerKind,
  type AvailableTable,
  type WorkspacePermissionSettings,
} from "../services";
import { DetailDialog } from "./DetailDialog";
import { AgentAvatar, AgentSessionView, StateBadge, unfinished, visibilityLabel, type AgentNavigation } from "./AgentSession";
import { AppIcon } from "./AppIcon";
import { appIcons } from "../icons";
import { formatAgo } from "../agentStore";

const ACCESS_MODE_OPTIONS: Array<{ value: AgentAccessMode; label: string; short: string; copy: string }> = [
  {
    value: "owner_edit",
    label: "Personal — read & edit",
    short: "Personal · Edit",
    copy: "Acts with your live workspace access. Edits are still attributed to this agent in history.",
  },
  {
    value: "owner_suggest",
    label: "Personal — read & suggest only",
    short: "Personal · Suggest",
    copy: "Reads anything you can see and proposes reviewable page suggestions, never editing directly.",
  },
  {
    value: "owner_read",
    label: "Personal — read-only",
    short: "Personal · Read",
    copy: "Reads pages and tables you can see, never making changes.",
  },
  {
    value: "shared",
    label: "Shared team agent — explicit shares & groups",
    short: "Shared",
    copy: "Only reaches spaces, tables, pages, and groups explicitly shared with this agent.",
  },
];

function accessModeShort(mode?: AgentAccessMode): string {
  return ACCESS_MODE_OPTIONS.find((item) => item.value === (mode ?? "shared"))?.short ?? "Shared";
}

function CopyableCode({ value, label }: { value: string; label?: string }) {
  const [copied, setCopied] = React.useState(false);
  return (
    <div className="agent-copy-row">
      {label && <div className="agent-copy-label">{label}</div>}
      <div className="agent-copy-box">
        <pre><code>{value}</code></pre>
        <button
          type="button"
          className="agent-button"
          onClick={() => {
            void navigator.clipboard?.writeText(value).then(() => {
              setCopied(true);
              window.setTimeout(() => setCopied(false), 1800);
            });
          }}
        >
          {copied ? "Copied" : "Copy"}
        </button>
      </div>
    </div>
  );
}

/** `/agents` and `/agents/s/<sessionId>`. An agent itself is a page (`/p/<blockId>`). */
export type AgentsRoute = { kind: "overview" } | { kind: "session"; sessionId: string };

export function agentsRoute(path: string): AgentsRoute | null {
  if (path === "/agents") return { kind: "overview" };
  const session = path.match(/^\/agents\/s\/([^/]+)$/);
  if (session) return { kind: "session", sessionId: decodeURIComponent(session[1]) };
  return null;
}

type Navigation = AgentNavigation & { openAgents(): void; openAgent(agentId: string): void };
type Props = { route: AgentsRoute; navigation: Navigation };

const open = (session: AgentSession) => !session.finishedAt;

const RAIL_FILTERS = [
  { id: "active", label: "Active", test: open },
  { id: "waiting", label: "Needs you", test: (session: AgentSession) => open(session) && session.state === "waiting" },
  { id: "finished", label: "Finished", test: (session: AgentSession) => !open(session) },
] as const;

/**
 * Split chat workspace for `/agents` and `/agents/s/<sessionId>`:
 * left sidebar lists agents & conversations, right pane shows the selected chat or a new-chat stage.
 */
export function AgentsScreen({ route, navigation }: Props) {
  const agents = useAgentStore((state) => state.agents);
  const sessions = useAgentStore((state) => state.sessions);
  const [filter, setFilter] = React.useState<(typeof RAIL_FILTERS)[number]["id"]>("active");
  const [agentFilter, setAgentFilter] = React.useState<string | null>(null);
  const [agentsCollapsed, setAgentsCollapsed] = React.useState(() => {
    try {
      return window.localStorage.getItem("draftet.agents.rail.agents_collapsed") === "1";
    } catch {
      return false;
    }
  });
  const [search, setSearch] = React.useState("");
  const [connecting, setConnecting] = React.useState(false);

  function toggleAgentsCollapsed() {
    setAgentsCollapsed((prev) => {
      const next = !prev;
      try {
        window.localStorage.setItem("draftet.agents.rail.agents_collapsed", next ? "1" : "0");
      } catch {
        // ignore storage errors
      }
      return next;
    });
  }

  const activeSessionId = route.kind === "session" ? route.sessionId : null;
  const all = React.useMemo(() => sortedSessions(sessions), [sessions]);
  const waitingCount = React.useMemo(() => all.filter((s) => open(s) && s.state === "waiting").length, [all]);

  const shown = React.useMemo(() => {
    const predicate = RAIL_FILTERS.find((item) => item.id === filter)!.test;
    const query = search.trim().toLowerCase();
    return all.filter((session) => {
      if (!predicate(session)) return false;
      if (agentFilter && session.agentId !== agentFilter) return false;
      if (query) {
        const hay = `${session.title ?? ""} ${session.agentName ?? ""} ${session.pageTitle ?? ""}`.toLowerCase();
        if (!hay.includes(query)) return false;
      }
      return true;
    });
  }, [all, filter, agentFilter, search]);

  return (
    <div className="agents-workspace" data-has-session={activeSessionId ? "true" : undefined}>
      <aside className="agents-rail" aria-label="Agent conversations">
        <header className="agents-rail-head">
          <strong>Agents</strong>
          <div className="agents-rail-head-actions">
            <button
              type="button"
              className="agent-button agent-button-primary agents-rail-new"
              onClick={() => navigation.openAgents()}
              title="Start a new conversation"
            >
              + New
            </button>
            <button
              type="button"
              className="agent-button agents-rail-connect"
              onClick={() => setConnecting(true)}
              title="Connect via MCP or ACP"
            >
              Connect
            </button>
          </div>
        </header>

        {agents.length > 0 && (
          <div className="agents-rail-agents" aria-label="Filter by agent">
            <button
              type="button"
              className="agents-rail-label-toggle"
              aria-expanded={!agentsCollapsed}
              onClick={toggleAgentsCollapsed}
            >
              <span>Agents ({agents.length})</span>
              <AppIcon icon={agentsCollapsed ? appIcons.chevronRight : appIcons.chevronDown} size={13} />
            </button>
            {!agentsCollapsed && (
              <div className="agents-rail-agent-list">
                {agents.map((agent) => {
                  const selected = agentFilter === agent.id;
                  return (
                    <div key={agent.id} className="agents-rail-agent-row" data-active={selected || undefined}>
                      <button
                        type="button"
                        className="agents-rail-agent-btn"
                        onClick={() => setAgentFilter(selected ? null : agent.id)}
                        title={selected ? "Show conversations from all agents" : `Filter conversations to ${agent.name}`}
                      >
                        <AgentAvatar agentId={agent.id} name={agent.name} size={20} />
                        <span className="agents-rail-agent-name">{agent.name}</span>
                        <OnlineDot online={agent.online} hasConnections={agent.hasConnections} />
                      </button>
                      <button
                        type="button"
                        className="agent-icon-button agents-rail-agent-settings"
                        aria-label={`Configure ${agent.name}`}
                        title={`Configure ${agent.name} (access, triggers, instructions)`}
                        onClick={() => navigation.openAgent(agent.id)}
                      >
                        <AppIcon icon={appIcons.settings} size={14} />
                      </button>
                    </div>
                  );
                })}
              </div>
            )}
          </div>
        )}

        <div className="agents-rail-controls">
          <div className="agents-rail-tabs" role="tablist" aria-label="Conversation filter">
            {RAIL_FILTERS.map((item) => (
              <button
                key={item.id}
                type="button"
                role="tab"
                aria-selected={filter === item.id}
                onClick={() => setFilter(item.id)}
              >
                {item.label}
                {item.id === "waiting" && waitingCount > 0 ? <span className="agents-rail-badge">{waitingCount}</span> : null}
              </button>
            ))}
          </div>
          {all.length > 5 && (
            <input
              type="search"
              className="agents-rail-search"
              value={search}
              onChange={(event) => setSearch(event.currentTarget.value)}
              placeholder="Filter conversations…"
              aria-label="Filter conversations"
            />
          )}
        </div>

        <div className="agents-rail-threads">
          {shown.length === 0 ? (
            <div className="agents-rail-empty">
              {agentFilter ? "No conversations with this agent." : filter === "finished" ? "No finished conversations." : "No conversations yet."}
            </div>
          ) : (
            shown.map((session) => (
              <button
                key={session.id}
                type="button"
                className="agents-thread-row"
                data-active={activeSessionId === session.id || undefined}
                onClick={() => navigation.openSession(session.id)}
              >
                <span
                  className="agents-thread-dot"
                  data-state={session.finishedAt ? "finished" : session.state}
                  aria-hidden="true"
                />
                <span className="agents-thread-body">
                  <span className="agents-thread-title">{session.title || "Untitled session"}</span>
                  <span className="agents-thread-meta">
                    <span>{session.agentName || "Agent"}</span>
                    {session.pageTitle && <span className="agents-thread-page">· {session.pageTitle}</span>}
                    {session.branch?.status === "open" && session.suggested && (
                      <span className="agents-thread-branch">· branch</span>
                    )}
                    <span>· {formatAgo(session.updatedAt)}</span>
                  </span>
                </span>
              </button>
            ))
          )}
        </div>
      </aside>

      <div className="agents-main">
        {route.kind === "session" ? (
          <div className="agents-main-session">
            <div className="agents-mobile-back">
              <button type="button" className="agent-link-button" onClick={() => navigation.openAgents()}>
                ← Conversations
              </button>
            </div>
            <AgentSessionView key={route.sessionId} sessionId={route.sessionId} navigation={navigation} />
          </div>
        ) : (
          <AgentsNewChat
            agents={agents}
            preferredAgentId={agentFilter}
            navigation={navigation}
            onConnect={() => setConnecting(true)}
          />
        )}
      </div>

      {connecting && <ConnectDialog onClose={() => setConnecting(false)} />}
    </div>
  );
}

/** Centered chat-app landing stage for starting a new conversation in `/agents`. */
function AgentsNewChat({
  agents,
  preferredAgentId,
  navigation,
  onConnect,
}: {
  agents: Agent[];
  preferredAgentId: string | null;
  navigation: Navigation;
  onConnect(): void;
}) {
  const [selectedId, setSelectedId] = React.useState<string | null>(preferredAgentId);
  const [prompt, setPrompt] = React.useState("");
  const [visibility, setVisibility] = React.useState<AgentSession["visibility"]>("team");
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const inputRef = React.useRef<HTMLTextAreaElement>(null);

  React.useEffect(() => {
    if (preferredAgentId) setSelectedId(preferredAgentId);
  }, [preferredAgentId]);

  const chosen =
    agents.find((agent) => agent.id === selectedId) ??
    agents.find((agent) => agent.online) ??
    agents[0] ??
    null;

  React.useEffect(() => {
    inputRef.current?.focus();
  }, [chosen?.id]);

  if (!chosen) {
    return (
      <div className="agents-new-chat">
        <div className="agents-new-chat-inner">
          <h1>No agents yet</h1>
          <p className="agent-muted">
            Create an agent from the sidebar (<strong>New → Agent</strong>) or connect Claude Code, Cursor, or Codex directly via MCP.
          </p>
          <div className="agents-new-chat-empty-actions">
            <button type="button" className="agent-button agent-button-primary" onClick={onConnect}>
              Connect an agent
            </button>
          </div>
        </div>
      </div>
    );
  }

  function start() {
    const text = prompt.trim();
    if (!text || !chosen) return;
    setBusy(true);
    setError(null);
    agentService
      .start({ agentId: chosen.id, prompt: text, visibility })
      .then((session) => {
        setPrompt("");
        useAgentStore.getState().putSessions([session]);
        navigation.openSession(session.id);
      })
      .catch((err) => setError(errorMessage(err)))
      .finally(() => setBusy(false));
  }

  return (
    <div className="agents-new-chat">
      <div className="agents-new-chat-inner">
        <div className="agents-new-chat-hero">
          <AgentAvatar agentId={chosen.id} name={chosen.name} size={40} />
          <h1>{chosen.name}</h1>
          <div className="agents-new-chat-sub">
            <OnlineDot online={chosen.online} hasConnections={chosen.hasConnections} />
            <span>
              {chosen.online ? "Connected" : chosen.hasConnections ? "MCP ready" : "Offline"} · {accessModeShort(chosen.accessMode)}
            </span>
            <button type="button" className="agent-link-button" onClick={() => navigation.openAgent(chosen.id)}>
              Configure
            </button>
          </div>
          {chosen.description && <p className="agent-muted agents-new-chat-desc">{chosen.description}</p>}
        </div>

        {agents.length > 1 && (
          <div className="agents-new-chat-picker" role="radiogroup" aria-label="Choose agent">
            {agents.map((agent) => (
              <button
                key={agent.id}
                type="button"
                className="agents-picker-pill"
                data-active={agent.id === chosen.id || undefined}
                onClick={() => setSelectedId(agent.id)}
              >
                <AgentAvatar agentId={agent.id} name={agent.name} size={18} />
                <span>{agent.name}</span>
                <OnlineDot online={agent.online} hasConnections={agent.hasConnections} />
              </button>
            ))}
          </div>
        )}

        <form
          className="agent-composer agents-new-chat-composer"
          onSubmit={(event) => {
            event.preventDefault();
            start();
          }}
        >
          <textarea
            ref={inputRef}
            value={prompt}
            rows={4}
            placeholder={`Message ${chosen.name}…`}
            onChange={(event) => setPrompt(event.currentTarget.value)}
            onKeyDown={(event) => {
              if (event.key === "Enter" && !event.shiftKey && !event.nativeEvent.isComposing) {
                event.preventDefault();
                start();
              }
            }}
          />
          <div className="agent-composer-actions">
            <label className="agent-project-switch agent-visibility-switch" title="Everyone with access to the agent can send messages, answer approvals and stop it">
              <select value={visibility} onChange={(event) => setVisibility(event.currentTarget.value as AgentSession["visibility"])}>
                <option value="team">{visibilityLabel(chosen.name, "team")}</option>
                <option value="private">{visibilityLabel(chosen.name, "private")}</option>
              </select>
            </label>
            <button type="submit" className="agent-button agent-button-primary" disabled={busy || !prompt.trim()}>
              {busy ? "Starting…" : "Send"}
            </button>
          </div>
        </form>
        {error && <div className="error">{error}</div>}
      </div>
    </div>
  );
}

function OnlineDot({ online, hasConnections }: { online: boolean; hasConnections?: boolean }) {
  const state = online ? "true" : hasConnections ? "mcp" : "false";
  const label = online ? "Connected" : hasConnections ? "MCP ready" : "Offline";
  return <span className="agent-online" data-online={state} title={label} aria-label={label} />;
}

/** How a program connects as an agent. */
function ConnectDialog({ onClose }: { onClose(): void }) {
  return (
    <DetailDialog
      title="Connect an agent"
      copy="Connect Claude Code, Cursor, Codex, or any MCP client in one command, or run an ACP agent for in-app sessions."
      onClose={onClose}
    >
      <ConnectHelp />
    </DetailDialog>
  );
}

function ConnectHelp() {
  const origin = window.location.origin;
  const mcpUrl = `${origin}/api/agent/v1/mcp`;
  const [tab, setTab] = React.useState<"mcp" | "acp">("mcp");

  return (
    <div className="settings-detail-section agent-connect-help">
      <div className="tasks-filters agent-connect-tabs" role="tablist" aria-label="Connection method">
        <button type="button" role="tab" aria-selected={tab === "mcp"} onClick={() => setTab("mcp")}>
          MCP (Claude Code / Cursor / Codex)
        </button>
        <button type="button" role="tab" aria-selected={tab === "acp"} onClick={() => setTab("acp")}>
          ACP / Custom Runner
        </button>
      </div>
      {tab === "mcp" ? (
        <>
          <p>Point any OAuth-capable MCP client at this endpoint. Your browser will open once to pick Personal or Shared access:</p>
          <CopyableCode label="MCP server URL" value={mcpUrl} />
          <CopyableCode label="Claude Code" value={`claude mcp add --transport http draftet ${mcpUrl}`} />
          <p className="agent-muted">
            Personal agents inherit your live permissions (read-only, suggest-only, or read &amp; edit) while still recording edits under the agent's name.
          </p>
        </>
      ) : (
        <>
          <p>To run Claude Code, Codex, or another ACP agent for in-app sessions and mentions, start the runner on your machine:</p>
          <CopyableCode
            label="ACP runner"
            value={`npx @draftet/agent-runner connect ${origin} -- npx -y @agentclientprotocol/claude-agent-acp\nnpx @draftet/agent-runner start`}
          />
          <p>The runner opens this page to authorize, then handles in-app sessions and triggers while it runs.</p>
          <p className="agent-muted">
            OAuth metadata: <code>{`${origin}/.well-known/oauth-authorization-server`}</code>
          </p>
        </>
      )}
    </div>
  );
}

/** Edits `agent`'s name (page title), description, and instructions. */
function AgentDialog({
  agent,
  onRenameTitle,
  onClose,
}: {
  agent: Agent;
  onRenameTitle?: (title: string) => Promise<void>;
  onClose(): void;
}) {
  const [name, setName] = React.useState(agent.name);
  const [description, setDescription] = React.useState(agent.description);
  const [instructions, setInstructions] = React.useState(agent.instructions ?? "");
  const [error, setError] = React.useState<string | null>(null);
  const [busy, setBusy] = React.useState(false);

  return (
    <DetailDialog title={`Edit ${agent.name}`} onClose={onClose}>
      {error && <div className="settings-error">{error}</div>}
      <form
        className="settings-detail-section"
        onSubmit={(event) => {
          event.preventDefault();
          setBusy(true);
          setError(null);
          const trimmedName = name.trim();
          const rename =
            onRenameTitle && trimmedName && trimmedName !== agent.name ? onRenameTitle(trimmedName) : Promise.resolve();
          rename
            .then(() => agentService.update(agent.id, { description, instructions }))
            .then((saved) => {
              useAgentStore.getState().putAgent(trimmedName ? { ...saved, name: trimmedName } : saved);
              onClose();
            })
            .catch((err) => setError(errorMessage(err)))
            .finally(() => setBusy(false));
        }}
      >
        {onRenameTitle && (
          <label>
            <span>Name</span>
            <input autoFocus value={name} onChange={(event) => setName(event.currentTarget.value)} required />
          </label>
        )}
        <label>
          <span>Description</span>
          <input autoFocus={!onRenameTitle} value={description} onChange={(event) => setDescription(event.currentTarget.value)} placeholder="Short summary of what this agent does" />
        </label>
        <label>
          <span>Instructions</span>
          <textarea
            rows={5}
            value={instructions}
            onChange={(event) => setInstructions(event.currentTarget.value)}
            placeholder="System instructions sent to this agent in every session and MCP connection…"
          />
        </label>
        <div className="settings-editor-actions">
          <span /><span />
          <button type="button" onClick={onClose}>Cancel</button>
          <button className="primary" type="submit" disabled={busy || (Boolean(onRenameTitle) && !name.trim())}>Save</button>
        </div>
      </form>
    </DetailDialog>
  );
}

/**
 * An agent's page (`blockId`): who can view it starts sessions, `canEdit` changes its description,
 * instructions and triggers, `canManage` its access and connections.
 */
export function AgentPage({
  blockId,
  workspaceId,
  canEdit,
  canManage,
  navigation,
  onRenameTitle,
}: {
  blockId: string;
  workspaceId?: string;
  canEdit: boolean;
  canManage: boolean;
  navigation: AgentNavigation;
  onRenameTitle?: (title: string) => Promise<void>;
}) {
  const agent = useAgentStore((state) => state.agents.find((item) => item.blockId === blockId));
  const agentId = agent?.id;
  const sessions = sortedSessions(useAgentStore((state) => state.sessions)).filter((session) => session.agentId === agentId);
  const [prompt, setPrompt] = React.useState("");
  const [visibility, setVisibility] = React.useState<AgentSession["visibility"]>("team");
  const [error, setError] = React.useState<string | null>(null);
  const [busy, setBusy] = React.useState(false);
  const [dialog, setDialog] = React.useState<"edit" | "connections" | "access" | "triggers" | null>(null);

  React.useEffect(() => {
    if (agentId) void agentService.sessions({ agentId }).then((list) => useAgentStore.getState().putSessions(list)).catch(() => undefined);
  }, [agentId]);

  // A new agent's page can come before the agent: it's made with it.
  React.useEffect(() => {
    if (!agentId) void loadAgents().catch(() => undefined);
  }, [agentId]);

  if (!agent) return <div className="agents-state">Loading…</div>;
  const startWith = agent.id;

  function start() {
    const text = prompt.trim();
    if (!text) return;
    setBusy(true);
    setError(null);
    agentService
      .start({ agentId: startWith, prompt: text, visibility })
      .then((session) => {
        useAgentStore.getState().putSessions([session]);
        navigation.openSession(session.id);
      })
      .catch((err) => setError(errorMessage(err)))
      .finally(() => setBusy(false));
  }

  return (
    <div className="agents-screen">
      <div className="agent-profile">
        <AgentAvatar agentId={agent.id} name={agent.name} size={44} />
        <div className="agent-profile-text">
          <div className="agent-profile-heading">
            <h1>{agent.name}</h1>
            <span className="agent-mode-pill">{accessModeShort(agent.accessMode)}</span>
          </div>
          {agent.description && <div className="agent-muted">{agent.description}</div>}
          <div className="agent-connection">
            <OnlineDot online={agent.online} hasConnections={agent.hasConnections} />
            {agent.online
              ? "Connected"
              : agent.hasConnections
                ? "MCP ready · Start draftet-agent-runner for in-app sessions."
                : "Not connected. Connect via MCP or draftet-agent-runner."}
          </div>
        </div>
        <div className="agent-profile-actions">
          <button type="button" className="agent-button" onClick={() => setDialog("access")}>Access</button>
          {canEdit && workspaceId && <button type="button" className="agent-button" onClick={() => setDialog("triggers")}>Triggers</button>}
          {canManage && <button type="button" className="agent-button" onClick={() => setDialog("connections")}>Connections</button>}
          {canEdit && <button type="button" className="agent-button" onClick={() => setDialog("edit")}>Edit</button>}
        </div>
      </div>
      {dialog === "edit" && <AgentDialog agent={agent} onRenameTitle={onRenameTitle} onClose={() => setDialog(null)} />}
      {dialog === "connections" && <AgentConnections agent={agent} onClose={() => setDialog(null)} />}
      {dialog === "access" && (
        <AgentAccessDialog
          agent={agent}
          workspaceId={workspaceId}
          canManage={canManage}
          navigation={navigation}
          onClose={() => setDialog(null)}
        />
      )}
      {dialog === "triggers" && workspaceId && (
        <AgentTriggersDialog agent={agent} workspaceId={workspaceId} onClose={() => setDialog(null)} />
      )}

      <form
        className="agent-composer agent-new-session"
        onSubmit={(event) => {
          event.preventDefault();
          start();
        }}
      >
        <textarea
          value={prompt}
          rows={3}
          placeholder={`Ask ${agent.name} something…`}
          onChange={(event) => setPrompt(event.currentTarget.value)}
          onKeyDown={(event) => {
            if (event.key === "Enter" && !event.shiftKey && !event.nativeEvent.isComposing) {
              event.preventDefault();
              start();
            }
          }}
        />
        <div className="agent-composer-actions">
          <label className="agent-project-switch agent-visibility-switch" title="Everyone with access to the agent can send messages, answer approvals and stop it">
            <select value={visibility} onChange={(event) => setVisibility(event.currentTarget.value as AgentSession["visibility"])}>
              <option value="team">{visibilityLabel(agent.name, "team")}</option>
              <option value="private">{visibilityLabel(agent.name, "private")}</option>
            </select>
          </label>
          <button type="submit" className="agent-button agent-button-primary" disabled={busy || !prompt.trim()}>New session</button>
        </div>
      </form>
      {error && <div className="error">{error}</div>}

      <div className="agents-section-head"><h2>Sessions</h2></div>
      <SessionList sessions={unfinished(sessions)} navigation={navigation} empty={`No sessions with ${agent.name} yet. Start one above, or ask it from a page's agent panel.`} />
      <FinishedSessions sessions={sessions.filter((session) => session.finishedAt)} navigation={navigation} />
    </div>
  );
}

/**
 * What the agent reaches on its own, plus its access mode (Personal vs Shared), group memberships,
 * and direct shares on spaces, tables, and pages.
 */
function AgentAccessDialog({
  agent,
  workspaceId,
  canManage,
  navigation,
  onClose,
}: {
  agent: Agent;
  workspaceId?: string;
  canManage: boolean;
  navigation: AgentNavigation;
  onClose(): void;
}) {
  const actorId = useAppStore((state) => state.auth.actorId);
  const [summary, setSummary] = React.useState<AgentAccessSummary | null>(null);
  const [settings, setSettings] = React.useState<WorkspacePermissionSettings | null>(null);
  const [tables, setTables] = React.useState<readonly AvailableTable[]>([]);
  const [pages, setPages] = React.useState<StoredBlock[]>([]);
  const [target, setTarget] = React.useState("");
  const [role, setRole] = React.useState<"viewer" | "editor">("editor");
  const [groupId, setGroupId] = React.useState("");
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  React.useEffect(() => {
    agentService.access(agent.id).then(setSummary).catch((err) => setError(errorMessage(err)));
  }, [agent.id]);

  React.useEffect(() => {
    if (!canManage || !workspaceId) return;
    void permissionService.workspaceSettings(workspaceId).then(setSettings).catch(() => undefined);
    void tableService.tableCatalog(workspaceId).then(setTables).catch(() => undefined);
    if (actorId) {
      void pageService
        .structure(workspaceId, actorId)
        .then((blocks) => setPages(blocks.filter((b) => b.alive && (b.type === "page" || b.type === "app"))))
        .catch(() => undefined);
    }
  }, [canManage, workspaceId, actorId]);

  const currentMode: AgentAccessMode = summary?.accessMode ?? agent.accessMode ?? "shared";
  const currentModeInfo = ACCESS_MODE_OPTIONS.find((item) => item.value === currentMode);
  const memberGroupIds = new Set(summary?.groups.map((g) => g.id) ?? []);
  const availableGroups = (settings?.groups ?? []).filter((g) => !memberGroupIds.has(g.id));
  const spaces = settings?.spaces ?? [];

  function changeMode(nextMode: AgentAccessMode) {
    setBusy(true);
    setError(null);
    agentService
      .update(agent.id, { accessMode: nextMode })
      .then((saved) => {
        useAgentStore.getState().putAgent(saved);
        return agentService.access(agent.id);
      })
      .then(setSummary)
      .catch((err) => setError(errorMessage(err)))
      .finally(() => setBusy(false));
  }

  function grantTarget(event: React.FormEvent) {
    event.preventDefault();
    if (!target) return;
    const [scopeType, scopeId] = target.split(":") as ["space" | "resource", string];
    setBusy(true);
    setError(null);
    agentService
      .grantAccess(agent.id, { scopeType, scopeId, role })
      .then((updated) => {
        setSummary(updated);
        setTarget("");
      })
      .catch((err) => setError(errorMessage(err)))
      .finally(() => setBusy(false));
  }

  function addGroup(event: React.FormEvent) {
    event.preventDefault();
    if (!groupId) return;
    setBusy(true);
    setError(null);
    agentService
      .grantAccess(agent.id, { groupId })
      .then((updated) => {
        setSummary(updated);
        setGroupId("");
      })
      .catch((err) => setError(errorMessage(err)))
      .finally(() => setBusy(false));
  }

  function revoke(values: { bindingId?: string; groupId?: string }) {
    setBusy(true);
    setError(null);
    agentService
      .revokeAccess(agent.id, values)
      .then(setSummary)
      .catch((err) => setError(errorMessage(err)))
      .finally(() => setBusy(false));
  }

  return (
    <DetailDialog
      title="Access"
      copy={`Control what ${agent.name} can reach on its own. In a session, access is always capped by what the person prompting can do.`}
      onClose={onClose}
    >
      {error && <div className="settings-error">{error}</div>}
      <div className="settings-detail-section">
        <label>
          <span>Access mode</span>
          {canManage ? (
            <select
              value={currentMode}
              disabled={busy}
              onChange={(event) => changeMode(event.currentTarget.value as AgentAccessMode)}
            >
              {ACCESS_MODE_OPTIONS.map((option) => {
                const personalOption = option.value !== "shared";
                const blocked = personalOption && summary !== null && summary.inPersonalSpace === false;
                return (
                  <option key={option.value} value={option.value} disabled={blocked}>
                    {option.label}
                  </option>
                );
              })}
            </select>
          ) : (
            <div className="agent-muted">{currentModeInfo?.label}</div>
          )}
        </label>
        {currentMode !== "shared" && (summary?.ownerName || agent.ownerName) && (
          <p className="oauth-mode-hint">
            Bound to <strong>{summary?.ownerName ?? agent.ownerName}</strong>'s permissions.
          </p>
        )}
        {summary?.inPersonalSpace === false && (
          <p className="oauth-mode-hint">
            Personal access modes are only available for agents in your private space. Agents in shared spaces use explicit shares and groups.
          </p>
        )}
        {currentModeInfo && <p className="oauth-mode-hint">{currentModeInfo.copy}</p>}
      </div>

      {summary && (
        <>
          <div className="settings-detail-section">
            <div className="agent-subhead">Groups</div>
            {summary.groups.length === 0 ? (
              <div className="agent-muted">Not in any groups.</div>
            ) : (
              <div className="agent-project-list">
                {summary.groups.map((group) => (
                  <div key={group.id} className="agent-project-row">
                    <span className="agent-project-text">
                      <strong>{group.name}</strong>
                    </span>
                    {group.canRemove && (
                      <button
                        type="button"
                        className="agent-link-button"
                        disabled={busy}
                        onClick={() => revoke({ groupId: group.id })}
                      >
                        Remove
                      </button>
                    )}
                  </div>
                ))}
              </div>
            )}
            {canManage && availableGroups.length > 0 && (
              <form className="agent-inline-form" onSubmit={addGroup}>
                <select value={groupId} onChange={(event) => setGroupId(event.currentTarget.value)} disabled={busy}>
                  <option value="">Add to a group…</option>
                  {availableGroups.map((group) => (
                    <option key={group.id} value={group.id}>
                      {group.name}
                    </option>
                  ))}
                </select>
                <button type="submit" className="agent-button" disabled={busy || !groupId}>
                  Add
                </button>
              </form>
            )}
          </div>

          <div className="settings-detail-section">
            <div className="agent-subhead">Shared spaces, tables &amp; pages</div>
            {summary.access.length === 0 ? (
              <div className="agent-muted">
                {currentMode === "shared"
                  ? `Nothing is shared with ${agent.name} yet.`
                  : "No explicit shares (using personal owner access above)."}
              </div>
            ) : (
              <div className="agent-project-list">
                {summary.access.map((entry, idx) => (
                  <div key={`${entry.bindingId ?? idx}:${entry.type}:${entry.id}`} className="agent-project-row">
                    <span className="agent-project-text">
                      {entry.type === "page" || entry.type === "table" || entry.type === "app" ? (
                        <button
                          type="button"
                          className="agent-link-button agent-access-title"
                          onClick={() => {
                            onClose();
                            navigation.openPage(entry.id);
                          }}
                        >
                          {entry.title || "Untitled"}
                        </button>
                      ) : (
                        <strong>{entry.title}</strong>
                      )}
                      <span>
                        {entry.type.charAt(0).toUpperCase() + entry.type.slice(1)} · {entry.role}
                        {entry.viaGroup ? ` · via ${entry.viaGroup}` : ""}
                      </span>
                    </span>
                    {entry.direct && entry.canRevoke && entry.bindingId && (
                      <button
                        type="button"
                        className="agent-link-button"
                        disabled={busy}
                        onClick={() => revoke({ bindingId: entry.bindingId ?? undefined })}
                      >
                        Remove
                      </button>
                    )}
                  </div>
                ))}
              </div>
            )}
            {canManage && (spaces.length > 0 || tables.length > 0 || pages.length > 0) && (
              <form className="agent-inline-form" onSubmit={grantTarget}>
                <select value={target} onChange={(event) => setTarget(event.currentTarget.value)} disabled={busy}>
                  <option value="">Share a space, table, or page…</option>
                  {spaces.length > 0 && (
                    <optgroup label="Spaces">
                      {spaces.map((space) => (
                        <option key={space.id} value={`space:${space.id}`}>
                          {space.name}
                        </option>
                      ))}
                    </optgroup>
                  )}
                  {tables.length > 0 && (
                    <optgroup label="Tables">
                      {tables.map((table) => (
                        <option key={table.id} value={`resource:${table.id}`}>
                          {table.name}
                        </option>
                      ))}
                    </optgroup>
                  )}
                  {pages.length > 0 && (
                    <optgroup label="Pages & Apps">
                      {pages.map((page) => (
                        <option key={page.id} value={`resource:${page.id}`}>
                          {page.text || "Untitled"}
                        </option>
                      ))}
                    </optgroup>
                  )}
                </select>
                <select value={role} onChange={(event) => setRole(event.currentTarget.value as "viewer" | "editor")} disabled={busy}>
                  <option value="editor">Editor</option>
                  <option value="viewer">Viewer</option>
                </select>
                <button type="submit" className="agent-button agent-button-primary" disabled={busy || !target}>
                  Share
                </button>
              </form>
            )}
          </div>
        </>
      )}
    </DetailDialog>
  );
}

/** Automated triggers that wake this agent into a new team session when a table row changes. */
function AgentTriggersDialog({
  agent,
  workspaceId,
  onClose,
}: {
  agent: Agent;
  workspaceId: string;
  onClose(): void;
}) {
  const [triggers, setTriggers] = React.useState<AgentTrigger[] | null>(null);
  const [tables, setTables] = React.useState<readonly AvailableTable[]>([]);
  const [fields, setFields] = React.useState<readonly { id: string; name: string; type: string }[]>([]);
  const [tableId, setTableId] = React.useState("");
  const [kind, setKind] = React.useState<AgentTriggerKind>("table_row_created");
  const [fieldId, setFieldId] = React.useState("");
  const [matchValue, setMatchValue] = React.useState("");
  const [promptTemplate, setPromptTemplate] = React.useState("");
  const [ignoreAgents, setIgnoreAgents] = React.useState(true);
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  const load = React.useCallback(() => {
    agentService.triggers(agent.id).then(setTriggers).catch((err) => setError(errorMessage(err)));
  }, [agent.id]);

  React.useEffect(load, [load]);

  React.useEffect(() => {
    void tableService.tableCatalog(workspaceId).then(setTables).catch(() => undefined);
  }, [workspaceId]);

  React.useEffect(() => {
    if (!tableId || kind !== "table_row_updated") {
      setFields([]);
      setFieldId("");
      return;
    }
    void tableService
      .tableStructure(workspaceId, tableId)
      .then((structure) => setFields(structure.table.fields))
      .catch(() => setFields([]));
  }, [workspaceId, tableId, kind]);

  function addTrigger(event: React.FormEvent) {
    event.preventDefault();
    if (!tableId || !promptTemplate.trim()) return;
    setBusy(true);
    setError(null);
    agentService
      .createTrigger(agent.id, {
        kind,
        tableId,
        fieldId: kind === "table_row_updated" && fieldId ? fieldId : null,
        matchValue: kind === "table_row_updated" && matchValue.trim() ? matchValue.trim() : null,
        promptTemplate: promptTemplate.trim(),
        ignoreAgents,
      })
      .then((created) => {
        setTriggers((prev) => [created, ...(prev ?? [])]);
        setPromptTemplate("");
        setMatchValue("");
        setFieldId("");
        setIgnoreAgents(true);
      })
      .catch((err) => setError(errorMessage(err)))
      .finally(() => setBusy(false));
  }

  function toggleTrigger(trigger: AgentTrigger) {
    setBusy(true);
    setError(null);
    agentService
      .updateTrigger(agent.id, trigger.id, { enabled: !trigger.enabled })
      .then((updated) => setTriggers((prev) => (prev ?? []).map((item) => (item.id === updated.id ? updated : item))))
      .catch((err) => setError(errorMessage(err)))
      .finally(() => setBusy(false));
  }

  function toggleIgnoreAgents(trigger: AgentTrigger) {
    setBusy(true);
    setError(null);
    const current = trigger.ignoreAgents ?? true;
    agentService
      .updateTrigger(agent.id, trigger.id, { ignoreAgents: !current })
      .then((updated) => setTriggers((prev) => (prev ?? []).map((item) => (item.id === updated.id ? updated : item))))
      .catch((err) => setError(errorMessage(err)))
      .finally(() => setBusy(false));
  }

  function removeTrigger(triggerId: string) {
    setBusy(true);
    setError(null);
    agentService
      .deleteTrigger(agent.id, triggerId)
      .then(() => setTriggers((prev) => (prev ?? []).filter((item) => item.id !== triggerId)))
      .catch((err) => setError(errorMessage(err)))
      .finally(() => setBusy(false));
  }

  return (
    <DetailDialog
      title="Triggers"
      copy={`Start a team session with ${agent.name} automatically when rows are created or updated. Triggered sessions use only ${agent.name}'s own shared/group access.`}
      onClose={onClose}
    >
      {error && <div className="settings-error">{error}</div>}
      <div className="settings-detail-section">
        {triggers?.length === 0 && <div className="agent-muted">No triggers yet.</div>}
        {triggers && triggers.length > 0 && (
          <div className="agent-project-list">
            {triggers.map((trigger) => (
              <div key={trigger.id} className="agent-project-row">
                <span className="agent-project-text">
                  <strong>
                    {trigger.tableName || "Table"} · {trigger.kind === "table_row_created" ? "Row created" : "Row updated"}
                    {trigger.fieldName ? ` (${trigger.fieldName}${trigger.matchValue ? ` = ${trigger.matchValue}` : ""})` : ""}
                    {trigger.ignoreAgents === false ? " · includes agent edits" : ""}
                  </strong>
                  <span>{trigger.promptTemplate}</span>
                </span>
                <button
                  type="button"
                  className="agent-link-button"
                  disabled={busy}
                  onClick={() => toggleIgnoreAgents(trigger)}
                  title={
                    trigger.ignoreAgents === false
                      ? "Currently fires on changes by other agents (capped at 3 hops). Click to ignore agent changes."
                      : "Currently ignores changes by agents. Click to allow other agents to trigger this."
                  }
                >
                  {trigger.ignoreAgents === false ? "Ignore agents" : "Allow agents"}
                </button>
                <button
                  type="button"
                  className="agent-link-button"
                  disabled={busy}
                  onClick={() => toggleTrigger(trigger)}
                >
                  {trigger.enabled ? "Pause" : "Resume"}
                </button>
                <button
                  type="button"
                  className="agent-link-button"
                  disabled={busy}
                  onClick={() => removeTrigger(trigger.id)}
                >
                  Delete
                </button>
              </div>
            ))}
          </div>
        )}
      </div>

      {agent.accessMode && agent.accessMode !== "shared" ? (
        <div className="settings-detail-section">
          <div className="agent-muted">
            Triggers are only available for shared team agents. Switch {agent.name} to <strong>Shared</strong> mode in Access to add automated triggers.
          </div>
        </div>
      ) : (
      <form className="settings-detail-section" onSubmit={addTrigger}>
        <div className="agent-subhead">New trigger</div>
        <label>
          <span>Table</span>
          <select value={tableId} onChange={(event) => setTableId(event.currentTarget.value)} required disabled={busy}>
            <option value="">Choose a table…</option>
            {tables.map((table) => (
              <option key={table.id} value={table.id}>
                {table.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          <span>Event</span>
          <select value={kind} onChange={(event) => setKind(event.currentTarget.value as AgentTriggerKind)} disabled={busy}>
            <option value="table_row_created">When a row is created</option>
            <option value="table_row_updated">When a row is updated</option>
          </select>
        </label>
        {kind === "table_row_updated" && (
          <>
            <label>
              <span>Field (optional)</span>
              <select value={fieldId} onChange={(event) => setFieldId(event.currentTarget.value)} disabled={busy}>
                <option value="">Any field</option>
                {fields.map((field) => (
                  <option key={field.id} value={field.id}>
                    {field.name}
                  </option>
                ))}
              </select>
            </label>
            <label>
              <span>Matches value (optional)</span>
              <input
                value={matchValue}
                onChange={(event) => setMatchValue(event.currentTarget.value)}
                placeholder="e.g. Needs Triage"
                disabled={busy}
              />
            </label>
          </>
        )}
        <label>
          <span>Prompt</span>
          <textarea
            rows={3}
            value={promptTemplate}
            onChange={(event) => setPromptTemplate(event.currentTarget.value)}
            placeholder='e.g. Triage "{{row_title}}" in {{table}} and set its priority.'
            required
            disabled={busy}
          />
        </label>
        <label className="agent-trigger-checkbox">
          <input
            type="checkbox"
            checked={ignoreAgents}
            onChange={(event) => setIgnoreAgents(event.currentTarget.checked)}
            disabled={busy}
          />
          <span>Ignore changes made by agents (prevents agent loops; chained runs are capped at 3 hops)</span>
        </label>
        <p className="oauth-mode-hint">
          Variables: <code>{"{{table}}"}</code>, <code>{"{{row_id}}"}</code>, <code>{"{{row_title}}"}</code>,{" "}
          <code>{"{{field}}"}</code>, <code>{"{{value}}"}</code>. Make sure the table is shared with {agent.name} in Access.
        </p>
        <div className="settings-editor-actions">
          <span /><span /><span />
          <button className="primary" type="submit" disabled={busy || !tableId || !promptTemplate.trim()}>
            Add trigger
          </button>
        </div>
      </form>
      )}
    </DetailDialog>
  );
}

/** The programs allowed to act as the agent. */
function AgentConnections({ agent, onClose }: { agent: Agent; onClose(): void }) {
  const [connections, setConnections] = React.useState<AgentConnection[] | null>(null);
  const [error, setError] = React.useState<string | null>(null);

  const load = React.useCallback(() => {
    agentService.connections(agent.id).then(setConnections).catch((err) => setError(errorMessage(err)));
  }, [agent.id]);

  // Again when the agent connects or goes offline: a new connection may have come.
  React.useEffect(load, [load, agent.online]);

  return (
    <DetailDialog title="Connections" copy={`The programs allowed to act as ${agent.name}. Revoking one signs it out at once.`} onClose={onClose}>
      {error && <div className="settings-error">{error}</div>}
      {connections?.length === 0 && <ConnectHelp />}
      {connections && connections.length > 0 && (
        <div className="settings-detail-section agent-project-list">
          {connections.map((connection) => (
            <div key={connection.id} className="agent-project-row">
              <span className="agent-project-text">
                <strong>{connection.clientName}</strong>
                <span>
                  {connection.grantedBy ? `Allowed by ${connection.grantedBy.name}` : "Allowed"} {formatAgo(connection.insertedAt)}
                  {connection.lastUsedAt ? ` · signed in ${formatAgo(connection.lastUsedAt)}` : ""}
                </span>
              </span>
              <button
                type="button"
                className="agent-link-button"
                onClick={() => agentService.revokeConnection(agent.id, connection.id).then(load).catch((err) => setError(errorMessage(err)))}
              >
                Revoke
              </button>
            </div>
          ))}
        </div>
      )}
    </DetailDialog>
  );
}

/** The finished sessions, shown on request. */
function FinishedSessions({ sessions, navigation }: { sessions: AgentSession[]; navigation: AgentNavigation }) {
  const [shown, setShown] = React.useState(false);
  if (sessions.length === 0) return null;
  return (
    <>
      <button type="button" className="agent-link-button agent-finished-toggle" onClick={() => setShown(!shown)}>
        {shown ? "Hide finished sessions" : `Finished sessions (${sessions.length})`}
      </button>
      {shown && <SessionList sessions={sessions} navigation={navigation} empty="" />}
    </>
  );
}

function SessionList({ sessions, navigation, empty }: { sessions: AgentSession[]; navigation: AgentNavigation; empty: string }) {
  if (sessions.length === 0) return <div className="agents-state">{empty}</div>;
  return (
    <div className="agent-session-list">
      {sessions.map((session) => (
        <button key={session.id} type="button" className="agent-session-row" onClick={() => navigation.openSession(session.id)}>
          <AgentAvatar agentId={session.agentId} name={session.agentName} size={24} />
          <span className="agent-session-row-text">
            <strong>{session.title || "Untitled session"}</strong>
            <span>
              {session.agentName}
              {session.pageId ? ` · on ${session.pageTitle || "Untitled"}` : " · direct"}
              {session.startedBy ? ` · ${session.startedBy.name}` : ""}
            </span>
          </span>
          <StateBadge state={session.state} finished={!!session.finishedAt} />
          <span className="agent-muted agent-session-row-time">{formatAgo(session.updatedAt)}</span>
        </button>
      ))}
    </div>
  );
}
