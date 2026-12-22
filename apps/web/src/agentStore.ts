import React from "react";
import { create } from "zustand";
import { useAppStore } from "./appStore";
import { isStaleRouteError } from "./client/errors";
import { agentService, followAgentSession, type Agent, type AgentActivity, type AgentSession, type AgentSessionAccess, type AgentSessionDetail } from "./services";

/** An activity as written, or as it streams (`streamed`). */
type KeptActivity = AgentActivity & { streamed?: boolean };

/**
 * What is kept of a session while it's shown: loaded over HTTP, then kept current. `missing`
 * once n says it doesn't exist or the user can't see it.
 */
type OpenSession = { loaded: boolean; missing?: boolean; access?: AgentSessionAccess; activities: KeptActivity[] };

/**
 * The workspace's agents and the sessions the user can see, kept current by the workspace
 * channel (`agent_session.updated`). The activities of the sessions shown (`open`) come as
 * `agent_activity.updated` when added or finished, and stream while they run
 * (`useAgentSessionDetail`).
 */
type AgentStore = {
  agents: Agent[];
  sessions: Record<string, AgentSession>;
  open: Record<string, OpenSession>;
  loaded: boolean;
  setAgents(agents: Agent[]): void;
  putAgent(agent: Agent): void;
  /**
   * The latest sessions loaded again: one not among them but as recent is gone (deleted, or the
   * user can't see it anymore). Older ones are beyond the list; open ones are checked on load.
   */
  setSessions(sessions: AgentSession[]): void;
  putSessions(sessions: AgentSession[]): void;
  /** Kept only for open sessions; see `mergeActivities`. */
  putActivities(sessionId: string, activities: readonly AgentActivity[], options?: { loaded?: boolean; streamed?: boolean; access?: AgentSessionAccess }): void;
  /** n says the session doesn't exist or the user can't see it (anymore). */
  removeSession(sessionId: string): void;
  /** The persistent workspace-wide agent sidebar: an open session, or the list + composer. */
  panel: PagePanel | null;
  showPanel(pageId?: string | null, sessionId?: string | null): void;
  openSessionPanel(sessionId: string): void;
  togglePanel(pageId?: string | null): void;
  /** Adds a block to what the next request on its page points at, and shows the panel. */
  pointAt(pageId: string, blockId: string): void;
  unpoint(blockId: string): void;
  closePanel(): void;
  reset(): void;
};

export type PagePanel = { pageId: string | null; sessionId: string | null; blockIds: string[] };

const running = (activity: AgentActivity) => activity.status === "running" || activity.status === "waiting";

/**
 * The newer of two versions of an activity wins. A streamed version keeps the `updatedAt` of the
 * version it was streamed on: it applies to that version while it runs, and a version written
 * after it replaces it.
 */
function mergeActivities(current: KeptActivity[], incoming: readonly AgentActivity[], streamed: boolean): KeptActivity[] {
  const byId = new Map(current.map((activity) => [activity.id, activity]));
  for (const activity of incoming) {
    const known = byId.get(activity.id);
    const newer = streamed
      ? !known || (running(known) && known.updatedAt === activity.updatedAt)
      : !known || known.updatedAt < activity.updatedAt || (known.updatedAt === activity.updatedAt && !known.streamed);
    if (newer) byId.set(activity.id, streamed ? { ...activity, streamed: true } : activity);
  }
  return [...byId.values()].sort((a, b) => a.position - b.position);
}

export const useAgentStore = create<AgentStore>((set) => ({
  agents: [],
  sessions: {},
  open: {},
  loaded: false,
  setAgents: (agents) => set({ agents, loaded: true }),
  putAgent: (agent) =>
    set((state) => ({
      // What the user may do with it comes with the list only.
      agents: state.agents.some((item) => item.id === agent.id)
        ? state.agents.map((item) => (item.id === agent.id ? { ...agent, canManage: agent.canManage ?? item.canManage } : item))
        : [...state.agents, agent].sort((a, b) => a.name.localeCompare(b.name)),
    })),
  setSessions: (sessions) =>
    set((state) => {
      const oldest = sessions.length === 0 ? "" : sessions.reduce((min, session) => (session.updatedAt < min ? session.updatedAt : min), sessions[0].updatedAt);
      const next: Record<string, AgentSession> = {};
      for (const session of Object.values(state.sessions)) {
        if (session.updatedAt < oldest || state.open[session.id]) next[session.id] = session;
      }
      for (const session of sessions) {
        const current = next[session.id];
        if (!current || current.updatedAt <= session.updatedAt) next[session.id] = session;
      }
      return { sessions: next };
    }),
  putSessions: (sessions) =>
    set((state) => {
      const next = { ...state.sessions };
      for (const session of sessions) {
        const current = next[session.id];
        if (!current || current.updatedAt <= session.updatedAt) next[session.id] = session;
      }
      return { sessions: next };
    }),
  putActivities: (sessionId, activities, options = {}) =>
    set((state) => {
      const open = state.open[sessionId];
      if (!open) return state;
      const next = {
        ...open,
        activities: mergeActivities(open.activities, activities, !!options.streamed),
        loaded: open.loaded || !!options.loaded,
        access: options.access ?? open.access,
        missing: false,
      };
      return { open: { ...state.open, [sessionId]: next } };
    }),
  removeSession: (sessionId) =>
    set((state) => {
      const { [sessionId]: _removed, ...sessions } = state.sessions;
      const open = state.open[sessionId];
      return {
        sessions,
        open: open ? { ...state.open, [sessionId]: { loaded: true, missing: true, activities: [] } } : state.open,
      };
    }),
  // The open sessions stay: their views follow them and load them again on connect.
  panel: null,
  showPanel: (pageId = null, sessionId = null) =>
    set((state) => ({
      panel: {
        pageId,
        sessionId,
        blockIds: pageId && state.panel?.pageId === pageId ? state.panel.blockIds : [],
      },
    })),
  openSessionPanel: (sessionId) =>
    set((state) => ({
      panel: {
        pageId: state.panel?.pageId ?? null,
        sessionId,
        blockIds: [],
      },
    })),
  togglePanel: (pageId = null) =>
    set((state) => (state.panel ? { panel: null } : { panel: { pageId, sessionId: null, blockIds: [] } })),
  pointAt: (pageId, blockId) =>
    set((state) => {
      const blockIds = state.panel?.pageId === pageId ? state.panel.blockIds : [];
      return { panel: { pageId, sessionId: null, blockIds: blockIds.includes(blockId) ? blockIds : [...blockIds, blockId] } };
    }),
  unpoint: (blockId) =>
    set((state) => (state.panel ? { panel: { ...state.panel, blockIds: state.panel.blockIds.filter((id) => id !== blockId) } } : {})),
  closePanel: () => set({ panel: null }),
  reset: () => set({ agents: [], sessions: {}, loaded: false, panel: null }),
}));

// How many views show each open session.
const openCounts = new Map<string, number>();

function openSession(sessionId: string): () => void {
  const count = openCounts.get(sessionId) ?? 0;
  openCounts.set(sessionId, count + 1);
  if (count === 0) {
    useAgentStore.setState((state) => ({ open: { ...state.open, [sessionId]: { loaded: false, activities: [] } } }));
    void loadSession(sessionId);
  }
  return () => {
    const left = (openCounts.get(sessionId) ?? 1) - 1;
    if (left > 0) return void openCounts.set(sessionId, left);
    openCounts.delete(sessionId);
    useAgentStore.setState((state) => {
      const { [sessionId]: _closed, ...open } = state.open;
      return { open };
    });
  };
}

async function loadSession(sessionId: string): Promise<void> {
  try {
    const detail: AgentSessionDetail = await agentService.get(sessionId);
    const store = useAgentStore.getState();
    store.putSessions([detail.session]);
    store.putActivities(sessionId, detail.activities, { loaded: true, access: detail.access });
  } catch (err) {
    if (isStaleRouteError(err)) useAgentStore.getState().removeSession(sessionId);
    // Offline: what's kept stays; the next connect loads it again.
  }
}

/** The open sessions again: events missed while offline may be gone (on every connect). */
export function reloadOpenSessions(): void {
  for (const sessionId of openCounts.keys()) void loadSession(sessionId);
}

/** An open session again, for what the user may do with it now (its sharing changed). */
export function reloadSession(sessionId: string): void {
  if (openCounts.has(sessionId)) void loadSession(sessionId);
}

/** Loads the agents and the latest sessions; on connect, and when who can see what changed. */
export async function loadAgents(): Promise<void> {
  const [agents, sessions] = await Promise.all([agentService.list(), agentService.sessions({})]);
  useAgentStore.getState().setAgents(agents);
  useAgentStore.getState().setSessions(sessions);
}

export function refreshAgents(): void {
  void agentService.list().then((agents) => useAgentStore.getState().setAgents(agents)).catch(() => undefined);
}

export function sortedSessions(sessions: Record<string, AgentSession>): AgentSession[] {
  return Object.values(sessions).sort((a, b) => (a.updatedAt < b.updatedAt ? 1 : -1));
}

/** The agent works on it, or will when it takes the first message. */
export const isActive = (session: AgentSession) => session.state === "pending" || session.state === "running";

/** A colour per agent: by its place among the workspace's agents, so they differ. */
const AGENT_COLORS = ["#d9730d", "#0f7b6c", "#6940a5", "#0b6e99", "#ad1a72", "#64473a"];
export function agentColor(agentId: string): string {
  const index = useAgentStore.getState().agents.findIndex((agent) => agent.id === agentId);
  if (index >= 0) return AGENT_COLORS[index % AGENT_COLORS.length];
  let hash = 0;
  for (const char of agentId) hash = (hash * 31 + char.charCodeAt(0)) | 0;
  return AGENT_COLORS[Math.abs(hash) % AGENT_COLORS.length];
}

/**
 * `activities` without the messages the agent hasn't taken yet: those are `queue`, in the order
 * they were sent.
 */
export type SessionDetail = { session: AgentSession; activities: AgentActivity[]; queue: AgentActivity[]; access: AgentSessionAccess };

/** Waiting for the agent (`pending`), or for the owner to approve it (`held`). */
const queued = (activity: AgentActivity) => activity.kind === "user_message" && (activity.status === "pending" || activity.status === "held");

/** A message removed, declined or stopped before the agent took it: it never was part of the session. */
const dropped = (activity: AgentActivity) => activity.kind === "user_message" && activity.status === "cancelled";

/**
 * A session with its activities, live while `enabled`: loaded over HTTP, then kept current by
 * the workspace's events and what streams on the session's channel.
 */
export function useAgentSessionDetail(sessionId: string | null, enabled = true): SessionDetail | "missing" | null {
  const token = useAppStore((state) => state.auth.token);
  const active = !!sessionId && !!token && enabled;
  const session = useAgentStore((state) => (sessionId ? state.sessions[sessionId] : undefined));
  const open = useAgentStore((state) => (active && sessionId ? state.open[sessionId] : undefined));

  React.useEffect(() => {
    if (!active || !sessionId || !token) return;
    const close = openSession(sessionId);
    const unfollow = followAgentSession(token, sessionId, {
      onJoined: (live) => useAgentStore.getState().putActivities(sessionId, live.activities, { streamed: true }),
      onActivity: (activity) => useAgentStore.getState().putActivities(sessionId, [activity], { streamed: true }),
    });
    return () => {
      unfollow();
      close();
    };
  }, [active, sessionId, token]);

  return React.useMemo(
    () =>
      open?.missing
        ? "missing"
        : session && open?.loaded
        ? {
            session,
            activities: open.activities.filter((activity) => !queued(activity) && !dropped(activity)),
            queue: open.activities.filter(queued),
            access: open.access ?? "view",
          }
        : null,
    [session, open],
  );
}

/**
 * Goes to an app path the way the browser's back and forward do: the app's `popstate` handler
 * shows it (`main.tsx`).
 */
export function navigateTo(path: string): void {
  window.history.pushState(null, "", path);
  window.dispatchEvent(new PopStateEvent("popstate"));
}

export const agentNavigation = {
  openSession: (sessionId: string) => navigateTo(`/agents/s/${encodeURIComponent(sessionId)}`),
  openPage: (pageId: string) => navigateTo(`/p/${encodeURIComponent(pageId)}`),
  openAgents: () => navigateTo("/agents"),
  /** An agent is its page. */
  openAgent: (agentId: string) => {
    const agent = useAgentStore.getState().agents.find((item) => item.id === agentId);
    navigateTo(agent ? `/p/${encodeURIComponent(agent.blockId)}` : "/agents");
  },
};

/** "mcp__draftet__add_blocks" → "add blocks"; other tools keep their title. */
export function toolTitle(title: unknown): string {
  if (typeof title !== "string" || title === "") return "Using a tool";
  const match = title.match(/^mcp__([^_]+)__(.+)$/);
  if (match) return `${match[2].replaceAll("_", " ")}${match[1] === "draftet" ? "" : ` (${match[1]})`}`;
  return title;
}

export function formatDuration(ms: number): string {
  const seconds = Math.max(0, Math.round(ms / 1000));
  if (seconds < 60) return `${seconds}s`;
  const minutes = Math.floor(seconds / 60);
  return `${minutes}m ${seconds % 60}s`;
}

export function formatAgo(iso: string): string {
  const seconds = Math.round((Date.now() - new Date(iso).getTime()) / 1000);
  if (seconds < 60) return "just now";
  if (seconds < 3600) return `${Math.floor(seconds / 60)}m ago`;
  if (seconds < 86400) return `${Math.floor(seconds / 3600)}h ago`;
  return new Date(iso).toLocaleDateString();
}

/** Re-renders every second while `active`, for running clocks. */
export function useTick(active: boolean): number {
  const [now, setNow] = React.useState(() => Date.now());
  React.useEffect(() => {
    if (!active) return;
    const timer = window.setInterval(() => setNow(Date.now()), 1000);
    return () => window.clearInterval(timer);
  }, [active]);
  return now;
}
