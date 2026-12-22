import React from "react";
import { graphemes, truncateGraphemes } from "../pageIcon.mjs";
import { useShallow } from "zustand/react/shallow";
import type { StoredBlock } from "db-js";
import { agentColor, agentNavigation, formatAgo, sortedSessions, useAgentStore } from "../agentStore";
import { appIcons } from "../icons";
import { agentService, errorMessage, type AgentSession } from "../services";
import { AgentAvatar, AgentSessionView, StateBadge, unfinished } from "./AgentSession";
import { AppIcon } from "./AppIcon";

export type CurrentPageContext = {
  id: string;
  title: string;
  type: StoredBlock["type"];
  blocks: readonly StoredBlock[];
  canEdit: boolean;
};

/**
 * Persistent right-hand Agent Sidebar: stays open as you navigate across pages, branches, tables,
 * apps, conversations, and Tasks so you can inspect an agent's edits/branches while continuing
 * the conversation beside your work.
 */
export function PageAgentPanel({ currentPage }: { currentPage: CurrentPageContext | null }) {
  const panel = useAgentStore((state) => state.panel);
  const all = useWorkspaceSessions();
  const [scope, setScope] = React.useState<"all" | "page">("all");
  const [showFinished, setShowFinished] = React.useState(false);

  if (!panel) return null;
  const close = () => useAgentStore.getState().closePanel();

  if (panel.sessionId) {
    return (
      <aside className="page-agent-panel" aria-label="Agent sidebar">
        <AgentSessionView
          key={panel.sessionId}
          sessionId={panel.sessionId}
          navigation={agentNavigation}
          onBack={() => useAgentStore.getState().showPanel(currentPage?.id ?? null, null)}
          onClose={close}
        />
      </aside>
    );
  }

  const pageSessions = currentPage ? all.filter((session) => session.pageId === currentPage.id) : [];
  const effectiveScope = currentPage && scope === "page" ? "page" : "all";
  const scoped = effectiveScope === "page" ? pageSessions : all;
  const openSessions = unfinished(scoped);
  const finishedCount = scoped.length - openSessions.length;
  const blockIds = currentPage && panel.pageId === currentPage.id ? panel.blockIds : [];

  return (
    <aside className="page-agent-panel" aria-label="Agent sidebar">
      <header className="page-agent-panel-head">
        <strong>Agents</strong>
        <div className="page-agent-panel-head-actions">
          <button
            type="button"
            className="agent-link-button"
            onClick={() => agentNavigation.openAgents()}
            title="Manage agents, connections, access, and triggers"
          >
            Manage
          </button>
          <button type="button" className="agent-icon-button" aria-label="Close" onClick={close}>
            <AppIcon icon={appIcons.close} size={16} />
          </button>
        </div>
      </header>
      <div className="page-agent-panel-body">
        <NewDrawerSession currentPage={currentPage} blockIds={blockIds} />
        <div className="page-agent-panel-section-row">
          <span className="page-agent-panel-section">Conversations</span>
          {currentPage && (
            <div className="page-agent-scope-tabs" role="tablist" aria-label="Filter conversations">
              <button type="button" role="tab" aria-selected={effectiveScope === "all"} onClick={() => setScope("all")}>
                All
              </button>
              <button type="button" role="tab" aria-selected={effectiveScope === "page"} onClick={() => setScope("page")}>
                This page{pageSessions.filter((s) => !s.finishedAt).length > 0 ? ` (${pageSessions.filter((s) => !s.finishedAt).length})` : ""}
              </button>
            </div>
          )}
        </div>
        {(showFinished ? scoped : openSessions).length === 0 && (
          <div className="agent-muted page-agent-empty">
            {effectiveScope === "page" ? "No conversations on this page yet." : "No active conversations yet."}
          </div>
        )}
        {(showFinished ? scoped : openSessions).map((session) => (
          <button
            key={session.id}
            type="button"
            className="page-agent-session"
            onClick={() => useAgentStore.getState().openSessionPanel(session.id)}
          >
            <AgentAvatar agentId={session.agentId} name={session.agentName} size={20} />
            <span className="page-agent-session-text">
              <strong>{session.title || "Untitled session"}</strong>
              <span>
                {session.agentName}
                {session.pageTitle ? ` · ${session.pageTitle}` : ""}
                {session.branch?.status === "open" && session.suggested ? " · branch ready" : ""} · {formatAgo(session.updatedAt)}
              </span>
            </span>
            <StateBadge state={session.state} finished={!!session.finishedAt} />
          </button>
        ))}
        {finishedCount > 0 && (
          <button type="button" className="agent-link-button agent-finished-toggle" onClick={() => setShowFinished(!showFinished)}>
            {showFinished ? "Hide finished sessions" : `Finished sessions (${finishedCount})`}
          </button>
        )}
      </div>
    </aside>
  );
}

function useWorkspaceSessions(): AgentSession[] {
  return useAgentStore(useShallow((state) => sortedSessions(state.sessions)));
}

/** Starts a new session from the Agent Sidebar, optionally attached to the current page/table/app. */
function NewDrawerSession({ currentPage, blockIds }: { currentPage: CurrentPageContext | null; blockIds: string[] }) {
  const agents = useAgentStore((state) => state.agents);
  const [agentId, setAgentId] = React.useState<string | null>(null);
  const [prompt, setPrompt] = React.useState("");
  const [attachPage, setAttachPage] = React.useState(true);
  const [suggest, setSuggest] = React.useState(true);
  const [visibility, setVisibility] = React.useState<AgentSession["visibility"]>("team");
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const textRef = React.useRef<HTMLTextAreaElement>(null);

  // Re-attach context when user switches to a different page or points at a block.
  React.useEffect(() => {
    setAttachPage(true);
  }, [currentPage?.id, blockIds.length]);

  const chosen = agents.find((agent) => agent.id === agentId) ?? agents[0];
  const byId = new Map((currentPage?.blocks ?? []).map((block) => [block.id, block]));
  const pointed = attachPage ? blockIds.filter((id) => byId.get(id)?.alive !== false) : [];
  const attached = attachPage && currentPage ? currentPage : null;
  const isTextPage = attached?.type === "page";
  const canSuggest = Boolean(isTextPage && attached?.canEdit);
  const mode: "suggest" | "direct" = canSuggest && suggest ? "suggest" : "direct";

  React.useEffect(() => {
    textRef.current?.focus();
  }, [blockIds.length]);

  if (agents.length === 0) return <div className="agent-muted page-agent-empty">No agents yet. Add one with New → Agent.</div>;

  function start() {
    const text = prompt.trim();
    if (!text || !chosen) return;
    setBusy(true);
    setError(null);
    agentService
      .start({
        agentId: chosen.id,
        prompt: text,
        ...(attached ? { pageId: attached.id, blockIds: pointed, mode } : {}),
        visibility,
      })
      .then((session) => {
        setPrompt("");
        for (const id of pointed) useAgentStore.getState().unpoint(id);
        useAgentStore.getState().putSessions([session]);
        useAgentStore.getState().openSessionPanel(session.id);
      })
      .catch((err) => setError(errorMessage(err)))
      .finally(() => setBusy(false));
  }

  const contextKind = attached?.type === "table" ? "Table" : attached?.type === "app" ? "App" : "Page";

  return (
    <form
      className="agent-composer page-agent-composer"
      onSubmit={(event) => {
        event.preventDefault();
        start();
      }}
    >
      {(attached || pointed.length > 0) && (
        <div className="page-agent-blocks">
          {attached && (
            <span className="page-agent-block page-agent-context-chip">
              <span>
                {contextKind}: {attached.title || "Untitled"}
              </span>
              <button type="button" aria-label="Detach current page context" title="Detach current page" onClick={() => setAttachPage(false)}>
                <AppIcon icon={appIcons.close} size={12} />
              </button>
            </span>
          )}
          {pointed.map((id) => (
            <span key={id} className="page-agent-block">
              <span>{blockLabel(byId.get(id))}</span>
              <button type="button" aria-label="Remove" onClick={() => useAgentStore.getState().unpoint(id)}>
                <AppIcon icon={appIcons.close} size={12} />
              </button>
            </span>
          ))}
        </div>
      )}
      {!attached && currentPage && (
        <button type="button" className="agent-link-button page-agent-reattach" onClick={() => setAttachPage(true)}>
          + Attach {currentPage.title || "current page"}
        </button>
      )}
      <textarea
        ref={textRef}
        value={prompt}
        rows={3}
        placeholder={
          pointed.length > 0
            ? `What should ${chosen?.name ?? "the agent"} do with ${pointed.length === 1 ? "this block" : "these blocks"}?`
            : attached
              ? `Ask ${chosen?.name ?? "the agent"} about ${attached.title || "this page"}…`
              : `Ask ${chosen?.name ?? "the agent"} anything…`
        }
        onChange={(event) => setPrompt(event.currentTarget.value)}
        onKeyDown={(event) => {
          if (event.key === "Enter" && !event.shiftKey && !event.nativeEvent.isComposing) {
            event.preventDefault();
            start();
          }
        }}
      />
      <div className="agent-composer-actions">
        {agents.length > 1 ? (
          <label className="agent-project-switch">
            <select value={chosen?.id} onChange={(event) => setAgentId(event.currentTarget.value)}>
              {agents.map((agent) => (
                <option key={agent.id} value={agent.id}>
                  {agent.name}
                  {agent.online ? " (online)" : agent.hasConnections ? " (MCP)" : " (offline)"}
                </option>
              ))}
            </select>
          </label>
        ) : (
          chosen && (
            <span
              className="page-agent-status"
              title={chosen.online ? "Runner connected" : chosen.hasConnections ? "Connected via MCP (offline for in-app sessions)" : "Offline"}
            >
              <span className="agent-online" data-online={chosen.online ? "true" : chosen.hasConnections ? "mcp" : "false"} />
              {chosen.online ? "Online" : chosen.hasConnections ? "MCP only" : "Offline"}
            </span>
          )
        )}
        {canSuggest && (
          <label className="agent-project-switch" title="Suggested changes go to a copy of the page that you review and merge">
            <select value={mode} onChange={(event) => setSuggest(event.currentTarget.value === "suggest")}>
              <option value="suggest">Suggest changes</option>
              <option value="direct">Edit directly</option>
            </select>
          </label>
        )}
        <label className="agent-project-switch" title="Who sees the session">
          <select value={visibility} onChange={(event) => setVisibility(event.currentTarget.value as AgentSession["visibility"])}>
            <option value="team">Everyone</option>
            <option value="private">Only me</option>
          </select>
        </label>
        <button type="submit" className="agent-button agent-button-primary" disabled={busy || !prompt.trim() || !chosen}>
          Send
        </button>
      </div>
      <div className="page-agent-reach">
        {attached
          ? reachText(chosen?.name ?? "The agent", mode, attached.canEdit, attached.type)
          : `${chosen?.name ?? "The agent"} works across everything shared with it.`}
      </div>
      {error && <div className="error">{error}</div>}
    </form>
  );
}

// What the session lets the agent do with the attached page/table/app.
function reachText(name: string, mode: "suggest" | "direct", canEdit: boolean, type: StoredBlock["type"]): string {
  if (type === "table") return canEdit ? `${name} reads and edits this table.` : `${name} reads this table.`;
  if (type === "app") return `${name} can inspect and call this app's functions.`;
  if (mode === "suggest") return `${name} reads this page and suggests changes on a branch.`;
  return canEdit ? `${name} reads and edits this page.` : `${name} reads this page.`;
}

function blockLabel(block: StoredBlock | undefined): string {
  const text = block?.text?.trim();
  if (!text) return "Empty block";
  return graphemes(text).length > 40 ? `${truncateGraphemes(text, 39)}…` : text;
}

/** In a block's margin: the sessions on its page that started pointing at it; opens the latest. */
export function BlockAgentMarker({ pageId, blockId }: { pageId: string; blockId: string }) {
  const session = useAgentStore((state) => {
    let latest: AgentSession | undefined;
    for (const item of Object.values(state.sessions)) {
      if (!item.finishedAt && item.pageId === pageId && item.blockIds.includes(blockId) && (!latest || item.updatedAt > latest.updatedAt)) latest = item;
    }
    return latest;
  });
  if (!session) return null;
  return (
    <button
      type="button"
      className="block-agent-marker"
      contentEditable={false}
      data-state={session.state}
      style={{ "--agent-color": agentColor(session.agentId) } as React.CSSProperties}
      title={`${session.agentName ?? "Agent"}: ${session.title}`}
      aria-label={`Open ${session.agentName ?? "the agent"}'s session`}
      onClick={() => useAgentStore.getState().openSessionPanel(session.id)}
    >
      <AgentAvatar agentId={session.agentId} name={session.agentName} size={18} />
    </button>
  );
}

/** The top bar's button: toggles the persistent Agent Sidebar from any page/branch/table/conversation. */
export function AgentPanelButton({ pageId }: { pageId: string }) {
  const open = useAgentStore((state) => state.panel !== null);
  const hasAgents = useAgentStore((state) => state.agents.length > 0);
  const liveState = useAgentStore((state) => {
    let running = false;
    for (const session of Object.values(state.sessions)) {
      if (session.finishedAt) continue;
      if (session.state === "waiting") return "waiting";
      if (session.state === "running" || session.state === "pending") running = true;
    }
    return running ? "running" : null;
  });
  if (!hasAgents) return null;
  return (
    <button
      className="page-actions-button agent-panel-toggle"
      type="button"
      aria-label="Agent sidebar"
      aria-pressed={open}
      title="Agent sidebar (⌘J / Ctrl+J)"
      onClick={() => useAgentStore.getState().togglePanel(pageId)}
    >
      <AppIcon icon={appIcons.robot} size={18} />
      {liveState && <span className="agent-panel-toggle-dot" data-state={liveState} aria-hidden="true" />}
    </button>
  );
}
