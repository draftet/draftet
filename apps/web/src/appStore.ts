import type { AccessSnapshot, ClientInfo, StoredWorkspaceUser, StoredWorkspace } from "db-js";
import { create } from "zustand";
import { emptyAccessSnapshot } from "./authorization";

export type AuthStatus = "loading" | "anonymous" | "authenticated";
export type SyncStatus = "idle" | "syncing" | "offline" | "error";

export type LocalAccount = StoredWorkspaceUser & {
  token: string;
  workspace: StoredWorkspace;
};

type PersistedAuth = {
  accounts: LocalAccount[];
  activeWorkspaceUserId: string | null;
};

export type AppStore = {
  auth: {
    status: AuthStatus;
    activeWorkspaceUserId: string | null;
    actorId: string | null;
    workspaceId: string | null;
    deviceId: string;
    token: string | null;
    accounts: LocalAccount[];
    workspaces: StoredWorkspace[];
  };
  sync: {
    status: SyncStatus;
    activePageId: string | null;
    lastError: string | null;
    pendingOutboxCount: number;
    storageStatus: string;
    /** Offline: page edits are held on this device and merged into their pages once back online. */
    connection: "online" | "offline";
    /** Pages whose offline edits are being merged; they can't be edited meanwhile. */
    mergingPageIds: string[];
    /** What happened to changes the server refused; shown until dismissed. */
    notice: { id: number; message: string; unsaved?: boolean } | null;
  };
  authorization: {
    actorId: string | null;
    workspaceId: string | null;
    generation: number;
    access: AccessSnapshot;
  };
  attention: {
    unreadByConversation: Record<string, number>;
    unreadNotificationsCount: number;
    notificationsVersion: number;
  };
  setClientInfo(info: ClientInfo, token: string): void;
  setActiveAccount(userId: string): void;
  removeActiveAccount(): void;
  /** The accounts saved in the local database, when the browser's storage lost them. */
  restoreAccounts(accounts: LocalAccount[], activeWorkspaceUserId: string | null): void;
  setAuthenticated(actorId: string, workspaceId: string): void;
  setAnonymous(): void;
  setSyncStatus(status: SyncStatus, lastError?: string | null): void;
  setActivePage(pageId: string | null): void;
  setPendingOutboxCount(count: number): void;
  setStorageStatus(storageStatus: string): void;
  setConnection(connection: "online" | "offline"): void;
  /** `unsaved`: with a button to the list of unsaved changes. */
  showNotice(message: string, options?: { unsaved?: boolean }): void;
  dismissNotice(): void;
  setMergingPageIds(pageIds: string[]): void;
  applyAccess(workspaceId: string, actorId: string, access: AccessSnapshot, generation: number): void;
  invalidateAuthorization(workspaceId: string): void;
  setConversationUnread(conversationId: string, count: number): void;
  /** Changes a channel's unread count by `delta`, never below zero. */
  adjustConversationUnread(conversationId: string, delta: number): void;
  setUnreadByConversation(unreadByConversation: Readonly<Record<string, number>>): void;
  clearConversationUnread(conversationId: string): void;
  setUnreadNotificationsCount(count: number): void;
  bumpNotificationsVersion(): void;
};

const persisted = loadPersistedAuth();
const activeAccount = persisted.accounts.find((account) => account.id === persisted.activeWorkspaceUserId) ?? null;

export const useAppStore = create<AppStore>((set, get) => ({
  auth: {
    status: activeAccount ? "authenticated" : "anonymous",
    activeWorkspaceUserId: activeAccount?.id ?? null,
    actorId: activeAccount?.id ?? null,
    workspaceId: null,
    deviceId: getOrCreateDeviceId(),
    token: activeAccount?.token ?? null,
    accounts: persisted.accounts,
    workspaces: [],
  },
  sync: {
    status: "idle",
    activePageId: null,
    lastError: null,
    pendingOutboxCount: 0,
    storageStatus: "Opening SQLite...",
    connection: "online",
    mergingPageIds: [],
    notice: null,
  },
  authorization: {
    actorId: activeAccount?.id ?? null,
    workspaceId: activeAccount?.workspace.id ?? null,
    generation: 0,
    access: emptyAccessSnapshot(),
  },
  attention: {
    unreadByConversation: {},
    unreadNotificationsCount: 0,
    notificationsVersion: 0,
  },
  setClientInfo: (info, token) =>
    set((state) => {
      const accounts = upsertAccount(state.auth.accounts, {
        ...info.workspaceUser,
        token,
        workspace: info.workspace,
      });

      persistAuth({ accounts, activeWorkspaceUserId: info.activeWorkspaceUserId });

      const sameAuthorizationSubject =
        state.authorization.actorId === info.activeWorkspaceUserId &&
        state.authorization.workspaceId === info.workspace.id;

      return {
        auth: {
          ...state.auth,
          status: "authenticated",
          activeWorkspaceUserId: info.activeWorkspaceUserId,
          actorId: info.activeWorkspaceUserId,
          workspaceId: info.workspace.id,
          token,
          accounts,
          workspaces: [info.workspace],
        },
        authorization: sameAuthorizationSubject
          ? state.authorization
          : {
              actorId: info.activeWorkspaceUserId,
              workspaceId: info.workspace.id,
              generation: state.authorization.generation + 1,
              access: emptyAccessSnapshot(),
            },
      };
    }),
  setActiveAccount: (userId) =>
    set((state) => {
      const account = state.auth.accounts.find((candidate) => candidate.id === userId) ?? null;
      persistAuth({ accounts: state.auth.accounts, activeWorkspaceUserId: account?.id ?? null });

      return {
        auth: {
          ...state.auth,
          status: account ? "authenticated" : "anonymous",
          activeWorkspaceUserId: account?.id ?? null,
          actorId: account?.id ?? null,
          workspaceId: account?.workspace.id ?? null,
          token: account?.token ?? null,
          workspaces: account ? [account.workspace] : [],
        },
        authorization: {
          actorId: account?.id ?? null,
          workspaceId: account?.workspace.id ?? null,
          generation: state.authorization.generation + 1,
          access: emptyAccessSnapshot(),
        },
      };
    }),
  restoreAccounts: (accounts, activeWorkspaceUserId) =>
    set((state) => {
      const active = accounts.find((account) => account.id === activeWorkspaceUserId) ?? accounts[0] ?? null;
      persistAuth({ accounts, activeWorkspaceUserId: active?.id ?? null });
      return {
        auth: {
          ...state.auth,
          status: active ? "authenticated" : "anonymous",
          activeWorkspaceUserId: active?.id ?? null,
          actorId: active?.id ?? null,
          token: active?.token ?? null,
          accounts,
        },
        authorization: {
          actorId: active?.id ?? null,
          workspaceId: active?.workspace.id ?? null,
          generation: state.authorization.generation + 1,
          access: emptyAccessSnapshot(),
        },
      };
    }),
  removeActiveAccount: () =>
    set((state) => {
      const accounts = state.auth.accounts.filter((account) => account.id !== state.auth.activeWorkspaceUserId);
      const next = accounts[0] ?? null;
      persistAuth({ accounts, activeWorkspaceUserId: next?.id ?? null });

      return {
        auth: {
          ...state.auth,
          status: next ? "authenticated" : "anonymous",
          activeWorkspaceUserId: next?.id ?? null,
          actorId: next?.id ?? null,
          workspaceId: next?.workspace.id ?? null,
          token: next?.token ?? null,
          accounts,
          workspaces: next ? [next.workspace] : [],
        },
        authorization: {
          actorId: next?.id ?? null,
          workspaceId: next?.workspace.id ?? null,
          generation: state.authorization.generation + 1,
          access: emptyAccessSnapshot(),
        },
      };
    }),
  setAuthenticated: (actorId, workspaceId) =>
    set((state) => {
      const sameAuthorizationSubject =
        state.authorization.actorId === actorId && state.authorization.workspaceId === workspaceId;

      return {
        auth: { ...state.auth, status: "authenticated", actorId, activeWorkspaceUserId: actorId, workspaceId },
        authorization: sameAuthorizationSubject
          ? state.authorization
          : {
              actorId,
              workspaceId,
              generation: state.authorization.generation + 1,
              access: emptyAccessSnapshot(),
            },
      };
    }),
  setAnonymous: () =>
    set((state) => {
      persistAuth({ accounts: [], activeWorkspaceUserId: null });
      return {
        auth: {
          ...state.auth,
          status: "anonymous",
          activeWorkspaceUserId: null,
          actorId: null,
          workspaceId: null,
          token: null,
          accounts: [],
          workspaces: [],
        },
        authorization: {
          actorId: null,
          workspaceId: null,
          generation: state.authorization.generation + 1,
          access: emptyAccessSnapshot(),
        },
      };
    }),
  setSyncStatus: (status, lastError = null) =>
    set((state) => ({
      sync: { ...state.sync, status, lastError },
    })),
  setActivePage: (pageId) =>
    set((state) => ({
      sync: { ...state.sync, activePageId: pageId },
    })),
  showNotice: (message, { unsaved = false } = {}) =>
    set((state) => ({
      sync: { ...state.sync, notice: { id: (state.sync.notice?.id ?? 0) + 1, message, unsaved } },
    })),
  dismissNotice: () =>
    set((state) => ({
      sync: { ...state.sync, notice: null },
    })),
  setPendingOutboxCount: (count) =>
    set((state) => ({
      sync: { ...state.sync, pendingOutboxCount: count },
    })),
  setStorageStatus: (storageStatus) =>
    set((state) => ({
      sync: { ...state.sync, storageStatus },
    })),
  setConnection: (connection) =>
    set((state) => (state.sync.connection === connection ? state : { sync: { ...state.sync, connection } })),
  setMergingPageIds: (mergingPageIds) =>
    set((state) => ({
      sync: { ...state.sync, mergingPageIds },
    })),
  applyAccess: (workspaceId, actorId, access, generation) =>
    set((state) => {
      if (
        state.authorization.workspaceId !== workspaceId ||
        state.authorization.actorId !== actorId ||
        state.authorization.generation !== generation ||
        access.capabilitySchema !== 1
      ) {
        return state;
      }

      // The same capabilities again keep the same object: what reads them doesn't render again.
      const current = state.authorization.access;
      const same =
        current.workspace === access.workspace &&
        Object.entries(access.spaces).every(([id, mask]) => current.spaces[id] === mask) &&
        Object.entries(access.resources).every(([id, mask]) => current.resources[id] === mask);
      if (same) return state;

      return {
        authorization: {
          ...state.authorization,
          access: {
            capabilitySchema: 1,
            workspace: access.workspace,
            spaces: { ...current.spaces, ...access.spaces },
            resources: { ...current.resources, ...access.resources },
          },
        },
      };
    }),
  invalidateAuthorization: (workspaceId) =>
    set((state) => {
      if (state.authorization.workspaceId !== workspaceId) return state;

      return {
        authorization: {
          ...state.authorization,
          generation: state.authorization.generation + 1,
          access: emptyAccessSnapshot(),
        },
      };
    }),
  setConversationUnread: (conversationId, count) =>
    set((state) => {
      const unreadByConversation = { ...state.attention.unreadByConversation };
      if (count > 0) unreadByConversation[conversationId] = count;
      else delete unreadByConversation[conversationId];
      return { attention: { ...state.attention, unreadByConversation } };
    }),
  adjustConversationUnread: (conversationId, delta) =>
    get().setConversationUnread(conversationId, Math.max(0, (get().attention.unreadByConversation[conversationId] ?? 0) + delta)),
  setUnreadByConversation: (unreadByConversation) =>
    set((state) => ({ attention: { ...state.attention, unreadByConversation: { ...unreadByConversation } } })),
  clearConversationUnread: (conversationId) =>
    set((state) => {
      if (!(conversationId in state.attention.unreadByConversation)) return state;
      const unreadByConversation = { ...state.attention.unreadByConversation };
      delete unreadByConversation[conversationId];
      return { attention: { ...state.attention, unreadByConversation } };
    }),
  setUnreadNotificationsCount: (count) =>
    set((state) => ({
      attention: { ...state.attention, unreadNotificationsCount: Math.max(0, count) },
    })),
  bumpNotificationsVersion: () =>
    set((state) => ({
      attention: { ...state.attention, notificationsVersion: state.attention.notificationsVersion + 1 },
    })),
}));

function upsertAccount(accounts: LocalAccount[], account: LocalAccount): LocalAccount[] {
  return [account, ...accounts.filter((candidate) => candidate.id !== account.id)];
}

function loadPersistedAuth(): PersistedAuth {
  const raw = localStorage.getItem("draftet-workspace-auth-v1");
  if (!raw) {
    return { accounts: [], activeWorkspaceUserId: null };
  }

  try {
    const parsed = JSON.parse(raw) as PersistedAuth;
    return {
      accounts: Array.isArray(parsed.accounts) ? parsed.accounts : [],
      activeWorkspaceUserId: parsed.activeWorkspaceUserId ?? null,
    };
  } catch {
    return { accounts: [], activeWorkspaceUserId: null };
  }
}

function persistAuth(auth: PersistedAuth): void {
  localStorage.setItem("draftet-workspace-auth-v1", JSON.stringify(auth));
}

function getOrCreateDeviceId() {
  const key = "draftet-device-id";
  const existing = localStorage.getItem(key);
  if (existing) return existing;

  const next = crypto.randomUUID();
  localStorage.setItem(key, next);
  return next;
}
