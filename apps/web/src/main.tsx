import React from "react";
import ReactDOM from "react-dom/client";
import type { Root } from "react-dom/client";
import type { LocalSnapshot, SidebarLayout, SidebarSection, StoredBlock } from "db-js";
import type { BlockType } from "protocol-js";
import { useAppStore } from "./appStore";
import { hasCapability } from "./authorization";
import { AuthScreen } from "./components/AuthScreen";
import { APP_OAUTH_AUTHORIZE_PATH, AppOAuthAuthorize } from "./components/AppOAuthAuthorize";
import { CLI_AUTHORIZE_PATH, CliAuthorize } from "./components/CliAuthorize";
import { OAUTH_AUTHORIZE_PATH, OAuthAuthorize } from "./components/OAuthAuthorize";
import { ConversationView } from "./components/ConversationView";
import { Editor } from "./components/Editor";
import { AppIcon } from "./components/AppIcon";
import { appIcons } from "./icons";
import { HomeButton } from "./components/HomeButton";
import { PagePeek } from "./components/PagePeek";
import { Sidebar, type SpaceTarget } from "./components/Sidebar";
import { SettingsModal, type SettingsPage } from "./components/SettingsModal";
import { SearchModal } from "./components/SearchModal";
import { TrashModal } from "./components/TrashModal";
import { SignOutDialog, UnsavedChangesModal } from "./components/UnsavedChangesModal";
import { useUnsentStore } from "./unsentStore";
import { registerOfflineApp } from "./offlineApp";
import { Topbar } from "./components/Topbar";
import { TasksScreen } from "./components/TasksScreen";
import { InboxScreen } from "./components/InboxScreen";
import { getMobilePushPlatform, setupMobilePushWakeup } from "./client/MobilePush";
import { CreateTaskModal } from "./components/CreateTaskModal";
import { AgentPage, AgentsScreen, agentsRoute } from "./components/AgentsScreen";
import { AppPage } from "./components/AppPage";
import { PageAgentPanel } from "./components/PageAgentPanel";
import { agentNavigation, loadAgents, reloadOpenSessions, reloadSession, useAgentStore } from "./agentStore";
import { shouldShowPageLoading } from "./navigationState.mjs";
import { useNarrow } from "./narrow";
import { useSidebarState } from "./sidebarState";
import { usePageOpening } from "./pageOpening";
import {
  authService,
  checkConnection,
  disconnectRealtime,
  errorMessage,
  isOwnTransaction,
  joinWorkspaceChannel,
  onLocalChanges,
  pageService,
  pagesChanged,
  pageSyncService,
  refreshAuthorization,
  resumePageSync,
  sendClientActivity,
  sidebarService,
  startPageSync,
  subscribePageChannel,
  syncService,
  tablesChanged,
  themeService,
  unsentService,
  type BlockTextCommand,
  type ChildType,
} from "./services";
import { patchStructure, withSpaceRoots } from "./sidebarStructure.mjs";
import { App as CapacitorApp } from "@capacitor/app";
import { Browser } from "@capacitor/browser";
import { isApp } from "./client/server";
import "./styles/index.css";
// Noto Color Emoji for Safari (OpenType-SVG); others use the COLRv1 build (`styles/emoji-font.css`).
import "@fontsource/noto-color-emoji";
import { applyThemeSettings } from "./themeRuntime";
import { loadWorkspaceColors, putWorkspaceColors } from "./workspaceColors";
import { loadCustomEmojis } from "./emoji";
import { messageIdFromSearch, replyIdFromSearch } from "./conversationHelpers.mjs";
import { viewIdFromSearch } from "./tableGrid.mjs";

function App() {
  const [data, setData] = React.useState<LocalSnapshot | null>(null);
  const [sidebarSections, setSidebarSections] = React.useState<SidebarSection[]>([]);
  const [sidebarLayout, setSidebarLayout] = React.useState<SidebarLayout | null>(null);
  const [sidebarBlocks, setSidebarBlocks] = React.useState<StoredBlock[]>([]);
  const [showAuth, setShowAuth] = React.useState(false);
  // Without a session in the browser's storage, the local database may still have one.
  const [restoring, setRestoring] = React.useState(() => !useAppStore.getState().auth.token);
  const [settingsOpen, setSettingsOpen] = React.useState(false);
  const [settingsInitialPage, setSettingsInitialPage] = React.useState<SettingsPage | undefined>(undefined);
  const [settingsInitialSpaceId, setSettingsInitialSpaceId] = React.useState<string | undefined>(undefined);
  const [searchOpen, setSearchOpen] = React.useState(false);
  const [trashOpen, setTrashOpen] = React.useState(false);
  const unsavedOpen = useUnsentStore((state) => state.open);
  /** How many changes only this device has, while asking whether to sign out. */
  const [signingOut, setSigningOut] = React.useState<number | null>(null);
  const [createTaskOpen, setCreateTaskOpen] = React.useState(false);
  const [pending, setPending] = React.useState(false);
  const [authCallbackPending, setAuthCallbackPending] = React.useState(() => new URLSearchParams(window.location.search).has("sso_code"));
  const [authCallbackError, setAuthCallbackError] = React.useState<string | null>(null);
  const [route, setRoute] = React.useState(window.location.pathname);
  const [targetMessageId, setTargetMessageId] = React.useState<string | null>(() =>
    messageIdFromSearch(window.location.search),
  );
  const [targetReplyId, setTargetReplyId] = React.useState<string | null>(() =>
    replyIdFromSearch(window.location.search),
  );
  // On a phone the sidebar is a screen of its own, opened over the page as a history entry, so
  // the system's back gesture closes it.
  const narrow = useNarrow();
  const sidebarState = useSidebarState(!narrow);
  const [homeOpen, setHomeOpen] = React.useState(() => Boolean(window.history.state?.home));
  const [peekData, setPeekData] = React.useState<LocalSnapshot | null>(null);
  const [peekError, setPeekError] = React.useState<string | null>(null);
  const [peekLoading, setPeekLoading] = React.useState(false);
  const sync = useAppStore((state) => state.sync);
  const auth = useAppStore((state) => state.auth);
  const access = useAppStore((state) => state.authorization.access);
  const pageOpeningTarget = usePageOpening((state) => state.target);
  const closeOpenedPage = usePageOpening((state) => state.closePage);
  const setPageOpenMode = usePageOpening((state) => state.setMode);
  const pageIsLoading = shouldShowPageLoading(route, data?.root.id ?? null);
  const agentPanelOpen = useAgentStore((state) => state.panel !== null);

  React.useEffect(() => {
    const params = new URLSearchParams(window.location.search);
    const connectionTest = params.get("sso_test");
    if (connectionTest) {
      window.opener?.postMessage({ type: "authentication_connection_test_completed", result: connectionTest }, window.location.origin);
      if (window.opener) window.close();
      return;
    }
    if (!params.has("sso_code") && !params.has("oidc_error")) return;

    const rawReturnTo = params.get("return_to");
    const returnTo =
      rawReturnTo && rawReturnTo.startsWith("/") && !rawReturnTo.startsWith("//") ? rawReturnTo : null;
    window.history.replaceState(null, "", returnTo ?? window.location.pathname);
    if (returnTo) setRoute(new URL(returnTo, window.location.origin).pathname);
    finishSso(params);
  }, []);

  // The app's sign-in comes back from the system's browser as `draftet://sso?…`.
  React.useEffect(() => {
    if (!isApp) return;
    const listener = CapacitorApp.addListener("appUrlOpen", ({ url }) => {
      const callback = new URL(url);
      if (callback.host !== "sso") return;
      void Browser.close().catch(() => undefined);
      setAuthCallbackPending(true);
      finishSso(callback.searchParams, finishAuth);
    });
    return () => void listener.then((handle) => handle.remove());
  }, []);

  // Android's back button closes what is open over the page first. On a phone it then goes from
  // the page to the sidebar and from there leaves the app; on a wider screen it goes back.
  const screenRef = React.useRef({ narrow, homeOpen });
  screenRef.current = { narrow, homeOpen };
  React.useEffect(() => {
    if (!isApp) return;
    const listener = CapacitorApp.addListener("backButton", ({ canGoBack }) => {
      if (closeOverlay()) return;
      const screen = screenRef.current;
      if (screen.narrow && !screen.homeOpen) openHome();
      else if (!screen.narrow && canGoBack) window.history.back();
      else void CapacitorApp.exitApp();
    });
    return () => void listener.then((handle) => handle.remove());
  }, []);

  function finishSso(params: URLSearchParams, done?: () => void) {
    const code = params.get("sso_code");
    const ssoError = params.get("oidc_error");
    if (ssoError || !code) {
      setAuthCallbackError(ssoErrorMessage(ssoError ?? "login_failed"));
      setAuthCallbackPending(false);
      return;
    }

    void authService.exchangeSso(code)
      .then(() => done?.())
      .catch((error) => setAuthCallbackError(errorMessage(error)))
      .finally(() => setAuthCallbackPending(false));
  }

  React.useEffect(() => {
    if (!restoring) return;
    void authService.restoreSaved().finally(() => setRestoring(false));
  }, []);

  React.useEffect(() => {
    function sessionExpired() {
      disconnectRealtime();
      setData(null);
      setSidebarSections([]);
      setSidebarBlocks([]);
      setSettingsOpen(false);
      setAuthCallbackError("Your session expired or was revoked. Sign in again.");
      setShowAuth(true);
    }

    window.addEventListener("authentication_session_expired", sessionExpired);
    return () => window.removeEventListener("authentication_session_expired", sessionExpired);
  }, []);

  // What the last session left unsaved shows right away; the conflicts come with the connection.
  const unsavedOf = data ? `${data.workspace.id}:${data.actor.id}` : null;
  React.useEffect(() => {
    useUnsentStore.getState().set({ changes: null, conflicts: {}, open: false });
    if (unsavedOf) void unsentService.refresh();
  }, [unsavedOf]);

  /** Shows the sidebar's sections as this device has them. */
  const refreshSidebar = React.useCallback(async (snapshot: LocalSnapshot | null) => {
    if (!snapshot) return;
    const sidebar = await pageService.sections(snapshot.workspace.id, snapshot.actor.id);
    setSidebarSections(sidebar.sections);
    setSidebarLayout(sidebar.layout ?? null);
  }, []);

  /** Loads the sidebar's sections from the server: when they can have changed elsewhere. */
  const syncSections = React.useCallback(async (snapshot: { workspace: { id: string }; actor: { id: string } } | null) => {
    if (!snapshot) return;
    // What the server sent, with the edits still on their way (`saveSidebar`).
    await sidebarService.sync(snapshot.workspace.id, snapshot.actor.id);
    const sidebar = await pageService.sections(snapshot.workspace.id, snapshot.actor.id);
    setSidebarSections(sidebar.sections);
    setSidebarLayout(sidebar.layout ?? null);
  }, []);

  // The sidebar's tree is the structure on this device: loaded once per workspace, then only the
  // pages that changed.
  const sidebarBlocksRef = React.useRef(sidebarBlocks);
  sidebarBlocksRef.current = sidebarBlocks;
  const structureOf = React.useRef<{ workspace: { id: string }; actor: { id: string } } | null>(null);
  const patchSidebar = React.useCallback(async (ids: string[]) => {
    const target = structureOf.current;
    if (!target || ids.length === 0) return;
    const found = await pageService.structure(target.workspace.id, target.actor.id, ids);
    if (structureOf.current !== target) return;
    const blocks = patchStructure(sidebarBlocksRef.current, ids, found);
    sidebarBlocksRef.current = blocks;
    setSidebarBlocks(blocks);
  }, []);
  const shownSections = React.useMemo(() => withSpaceRoots(sidebarSections, sidebarBlocks), [sidebarSections, sidebarBlocks]);

  // The page last asked for; an older navigation finishing later mustn't replace it.
  const openingPageId = React.useRef<string | null>(null);
  const shownPageId = React.useRef<string | null>(null);
  shownPageId.current = data?.root.id ?? null;

  /** Shows the page as this device has it, if it does, while it's brought up to date. */
  const showCachedPage = React.useCallback(async (pageId: string) => {
    const cached = await pageService.loadCachedPage(pageId);
    const activeUserId = useAppStore.getState().auth.activeWorkspaceUserId;
    if (cached?.root.id === pageId && cached.actor.id === activeUserId && openingPageId.current === pageId) setData(cached);
  }, []);

  /** Opens the page from this device at once, then from the server. */
  const openPage = React.useCallback(async (pageId: string) => {
    openingPageId.current = pageId;
    await showCachedPage(pageId);
    const snapshot = await syncService.openPage(pageId);
    if (openingPageId.current !== pageId) return;
    setData(snapshot);
    await refreshSidebar(snapshot);
  }, [refreshSidebar, showCachedPage]);

  const load = React.useCallback(async () => {
    const pageId = pageIdFromPath();
    openingPageId.current = pageId;
    if (pageId) await showCachedPage(pageId);
    const snapshot = await syncService.openInitialPage();
    if (openingPageId.current !== pageId) return;
    setData(snapshot);
    await refreshSidebar(snapshot);
  }, [refreshSidebar, showCachedPage]);

  React.useEffect(() => {
    if (!auth.token) return;
    load().catch((err) => useAppStore.getState().setSyncStatus("error", errorMessage(err)));
  }, [auth.token, load]);

  const workspaceId = data?.workspace.id;
  const actorId = data?.actor.id;
  React.useEffect(() => {
    if (!auth.token || !workspaceId) return;
    themeService.get().then(applyThemeSettings, () => undefined);
    loadCustomEmojis(workspaceId).catch(() => undefined);
    loadWorkspaceColors(workspaceId).catch(() => undefined);
  }, [auth.token, workspaceId, actorId]);

  React.useEffect(() => {
    if (data?.root.type === "conversation") {
      useAppStore.getState().clearConversationUnread(data.root.id);
    }
  }, [data?.root.id, data?.root.type]);

  React.useEffect(() => {
    if (!auth.token || !data) return;
    // Joined once per workspace user, not again for every page opened: requests in flight would
    // lose their answers. The page shown is read when an event comes (`shownPageId`).
    const workspaceData = data;
    const reloadShownPage = async () => {
      const pageId = shownPageId.current;
      if (!pageId) return;
      let snapshot = await pageService.loadCachedPage(pageId);
      // Opened offline without its content: load it now that the server may be reachable.
      if (snapshot?.contentMissing) {
        await syncService.syncPage(pageId);
        snapshot = await pageService.loadCachedPage(pageId);
      }
      if (snapshot?.root.id === pageId && shownPageId.current === pageId) setData(snapshot);
    };

    // Edits made while offline wait on this device; merge and send them as soon as the server is
    // reachable again, not only with the next edit.
    const sendQueuedEdits = () => {
      void syncService
        .goOnline(data.workspace.id, data.actor.id)
        .then(reloadShownPage)
        .catch(() => undefined);
    };
    const goOffline = () => void syncService.goOffline(data.workspace.id, data.actor.id);
    // Online and offline follow the socket (`onConnected`, `onDisconnected`); browser network
    // changes and waking/foregrounding the tab are reasons to probe it right away.
    const checkOnVisible = () => {
      if (document.visibilityState === "visible") checkConnectionNow();
    };
    window.addEventListener("online", checkConnectionNow);
    window.addEventListener("offline", checkConnectionNow);
    window.addEventListener("pageshow", checkConnectionNow);
    document.addEventListener("visibilitychange", checkOnVisible);

    // Unread channels count on from the join's counts: events after `unreadThrough` change them.
    let unreadThrough = Number.POSITIVE_INFINITY;
    let lastReadAt = new Map<string, string>();

    useAgentStore.getState().reset();
    const leave = joinWorkspaceChannel(auth.token, data.workspace.id, {
      onConnected: (unread) => {
        const { [shownPageId.current ?? ""]: _shown, ...counts } = unread.unreadByConversation;
        useAppStore.getState().setUnreadByConversation(counts);
        if (typeof unread.unreadNotificationsCount === "number") {
          useAppStore.getState().setUnreadNotificationsCount(unread.unreadNotificationsCount);
        }
        unreadThrough = unread.unreadThrough;
        lastReadAt = new Map(Object.entries(unread.lastReadAtByConversation));
        sendQueuedEdits();
        resumePageSync();
        void loadAgents().catch(() => undefined);
        reloadOpenSessions();
        // Changes to them while disconnected aren't sent again.
        void loadWorkspaceColors(data.workspace.id).catch(() => undefined);
      },
      onDisconnected: goOffline,
      onColorsChanged: (colors) => putWorkspaceColors(data.workspace.id, colors),
      onEvent: (event) => {
        if (event.type === "tables.changed") {
          tablesChanged(event.data.tableIds ?? []);
          return;
        }

        // The server can't tell what changed in between (it took over from another): catch up.
        if (event.type === "pages.stale") {
          resumePageSync();
          return;
        }

        if (event.type === "pages.changed") {
          pagesChanged({ pages: event.data.pages ?? [], removed: event.data.removed ?? [] });
          return;
        }

        if (event.type === "agent_session.updated") {
          if (event.data.session) useAgentStore.getState().putSessions([event.data.session]);
          if (event.data.session && event.data.sharingChanged) reloadSession(event.data.session.id);
          return;
        }

        if (event.type === "agent.updated") {
          if (event.data.agent) useAgentStore.getState().putAgent(event.data.agent);
          return;
        }

        if (event.type === "agent_activity.updated") {
          const { sessionId, activity } = event.data;
          if (sessionId && activity) useAgentStore.getState().putActivities(sessionId, [activity]);
          return;
        }

        if (
          event.type === "notification.created" ||
          event.type === "notification.updated" ||
          event.type === "notification.read_all"
        ) {
          if (typeof event.data.unreadCount === "number") {
            useAppStore.getState().setUnreadNotificationsCount(event.data.unreadCount);
          }
          useAppStore.getState().bumpNotificationsVersion();
          return;
        }

        if (event.type === "authorization.invalidated") {
          // Who can see what changed: the catch-up brings the pages concerned (`Backend.PageSync`).
          resumePageSync();
          void loadAgents().catch(() => undefined);
          reloadOpenSessions();
          void Promise.all([
            refreshAuthorization(data.workspace.id),
            syncSections(workspaceData),
          ]).catch((err) => useAppStore.getState().setSyncStatus("error", errorMessage(err)));
          return;
        }

        if (event.type === "conversation.created" || event.data.sectionsChanged) {
          void syncSections(workspaceData).catch((err) =>
            useAppStore.getState().setSyncStatus("error", errorMessage(err)),
          );
        }

        const shown = shownPageId.current;
        if (
          event.type === "page.changed" &&
          shown &&
          !isOwnTransaction(event.data.clientTransactionId) &&
          event.data.pageIds?.includes(shown)
        ) {
          void syncService
            .applyRemoteChange(shown, event.data)
            .then(reloadShownPage)
            .catch((err) => useAppStore.getState().setSyncStatus("error", errorMessage(err)));
        }

        if (
          event.type === "message.created" ||
          event.type === "message.deleted" ||
          event.type === "conversation.read"
        ) {
          const workspaceEvent = event.data.event;
          const message = workspaceEvent?.data.message;

          // A message from someone else in a channel not shown; a deleted one was unread if it
          // came after the channel was last read.
          if (
            (event.type === "message.created" || event.type === "message.deleted") &&
            message &&
            !workspaceEvent.data.thread &&
            message.authorId !== data.actor.id &&
            message.conversationId !== shownPageId.current &&
            event.workspaceSequence > unreadThrough
          ) {
            const readAt = lastReadAt.get(message.conversationId);
            const unread = !readAt || !message.insertedAt || message.insertedAt > readAt;
            if (event.type === "message.created") useAppStore.getState().adjustConversationUnread(message.conversationId, 1);
            else if (unread) useAppStore.getState().adjustConversationUnread(message.conversationId, -1);
          }

          if (
            event.type === "conversation.read" &&
            workspaceEvent?.data.userId === data.actor.id &&
            workspaceEvent.data.conversationId
          ) {
            const conversationId = workspaceEvent.data.conversationId as string;
            useAppStore.getState().clearConversationUnread(conversationId);
            if (typeof workspaceEvent.data.lastReadAt === "string") lastReadAt.set(conversationId, workspaceEvent.data.lastReadAt);
          }

          window.dispatchEvent(new CustomEvent("workspace_message_event", { detail: workspaceEvent }));
        }
      },
      onResyncRequired: () => {
        const pageId = shownPageId.current;
        resumePageSync();
        void Promise.all([
          refreshAuthorization(data.workspace.id),
          syncSections(workspaceData),
          pageId ? syncService.syncPage(pageId).then(reloadShownPage) : undefined,
        ]).catch((err) => useAppStore.getState().setSyncStatus("error", errorMessage(err)));
      },
    });

    return () => {
      window.removeEventListener("online", checkConnectionNow);
      window.removeEventListener("offline", checkConnectionNow);
      window.removeEventListener("pageshow", checkConnectionNow);
      document.removeEventListener("visibilitychange", checkOnVisible);
      leave();
    };
  }, [auth.token, data?.actor.id, data?.workspace.id, syncSections]);

  const [keptOffline, setKeptOffline] = React.useState(false);
  React.useEffect(() => {
    const pageId = data?.root.id;
    if (!pageId) return;
    let current = true;
    void pageSyncService.isKeptOffline(pageId).then((kept) => current && setKeptOffline(kept));
    return () => {
      current = false;
    };
  }, [data?.root.id]);

  // Refused changes were undone or set aside (`Sync`): show the sidebar and the page as they are now.
  const noticeId = sync.notice?.id;
  React.useEffect(() => {
    if (noticeId === undefined || !data) return;
    void syncSections(data).catch(() => undefined);
    const pageId = shownPageId.current;
    if (!pageId) return;
    void pageService.loadCachedPage(pageId).then((snapshot) => {
      if (snapshot?.root.id === pageId && shownPageId.current === pageId) setData(snapshot);
    });
  }, [noticeId]);

  // Keeps the workspace's structure on this device; shows what changed in the sidebar and on the
  // page shown.
  React.useEffect(() => {
    if (!auth.token || !data) return;
    const { id: workspaceId } = data.workspace;
    const { id: actorId } = data.actor;

    const target = { workspace: { id: workspaceId }, actor: { id: actorId } };
    structureOf.current = target;
    void pageService.structure(workspaceId, actorId).then((blocks) => {
      if (structureOf.current !== target) return;
      sidebarBlocksRef.current = blocks;
      setSidebarBlocks(blocks);
    });
    const stopLocal = onLocalChanges((changedWorkspaceId, ids) => {
      if (changedWorkspaceId === workspaceId) void patchSidebar(ids);
    });

    const stopSync = startPageSync(workspaceId, (pageIds) => {
      void patchSidebar(pageIds);

      const pageId = shownPageId.current;
      if (pageId && pageIds.includes(pageId)) {
        void syncService
          .syncPage(pageId, { onlyIfChanged: true })
          .then(() => pageService.loadCachedPage(pageId))
          .then((snapshot) => {
            if (snapshot?.root.id === pageId && shownPageId.current === pageId) setData(snapshot);
          })
          .catch(() => undefined);
      }
    });

    return () => {
      stopLocal();
      stopSync();
      if (structureOf.current === target) structureOf.current = null;
    };
  }, [auth.token, data?.workspace.id, data?.actor.id, patchSidebar]);

  React.useEffect(() => {
    function handlePopState() {
      setHomeOpen(Boolean(window.history.state?.home));
      setRoute(window.location.pathname);
      setTargetMessageId(messageIdFromSearch(window.location.search));
      setTargetReplyId(replyIdFromSearch(window.location.search));
      if (isInboxRoute(window.location.pathname) || isTasksRoute(window.location.pathname) || agentsRoute(window.location.pathname)) {
        closeOpenedPage();
        return;
      }
      const pageId = pageIdFromPath();
      if (!pageId || pageId === shownPageId.current) return;
      openPage(pageId).catch((err) => useAppStore.getState().setSyncStatus("error", errorMessage(err)));
    }

    window.addEventListener("popstate", handlePopState);
    return () => window.removeEventListener("popstate", handlePopState);
  }, [closeOpenedPage, openPage]);

  function pushPath(path: string) {
    window.history.pushState(null, "", path);
    setHomeOpen(false);
  }

  function openHome() {
    window.history.pushState({ home: true }, "", window.location.pathname);
    setHomeOpen(true);
  }

  const navigatePage = React.useCallback(async (pageId: string, messageId?: string | null, replyId?: string | null, viewId?: string | null) => {
    closeOpenedPage();
    const encoded = encodeURIComponent(pageId);
    const params = new URLSearchParams();
    if (messageId) params.set("message", messageId);
    if (replyId) params.set("reply", replyId);
    if (viewId) params.set("view", viewId);
    const query = params.size > 0 ? `?${params.toString()}` : "";
    pushPath(`/p/${encoded}${query}`);
    setRoute(`/p/${encoded}`);
    setTargetMessageId(messageId ?? null);
    setTargetReplyId(replyId ?? null);
    if (pageId === shownPageId.current) {
      if (viewId) window.dispatchEvent(new PopStateEvent("popstate"));
      return;
    }
    await openPage(pageId);
  }, [closeOpenedPage, openPage]);

  const navigateInternalHref = React.useCallback((href: string) => {
    try {
      const parsed = new URL(href, window.location.origin);
      const match = /^\/p\/([^/?#]+)/.exec(parsed.pathname);
      if (!match) return;
      const pageId = decodeURIComponent(match[1]);
      const msgId = messageIdFromSearch(parsed.search);
      const replyId = replyIdFromSearch(parsed.search);
      const viewId = viewIdFromSearch(parsed.search);
      void navigatePage(pageId, msgId, replyId, viewId).catch((err) =>
        useAppStore.getState().setSyncStatus("error", errorMessage(err)),
      );
    } catch {
      return;
    }
  }, [navigatePage]);

  const navigateTasks = React.useCallback((viewId?: string | null) => {
    closeOpenedPage();
    const path = viewId ? `/tasks/${encodeURIComponent(viewId)}` : "/tasks";
    pushPath(path);
    setRoute(path);
  }, [closeOpenedPage]);

  const navigateInbox = React.useCallback(() => {
    closeOpenedPage();
    pushPath("/inbox");
    setRoute("/inbox");
  }, [closeOpenedPage]);

  const navigateNotificationTarget = React.useCallback((targetUrl: string) => {
    try {
      const parsed = new URL(targetUrl, window.location.origin);
      const path = parsed.pathname;
      if (path === "/inbox") {
        navigateInbox();
        return;
      }
      if (path.startsWith("/agents/s/")) {
        const sessionId = decodeURIComponent(path.slice("/agents/s/".length));
        if (sessionId) {
          agentNavigation.openSession(sessionId);
          return;
        }
      }
      if (path.startsWith("/agents")) {
        agentNavigation.openAgents();
        return;
      }
      if (path.startsWith("/tasks")) {
        navigateTasks(taskViewIdFromRoute(path));
        return;
      }
      const pageMatch = /^\/(?:p\/)?([^/?#]+)/.exec(path);
      if (pageMatch) {
        const pageId = decodeURIComponent(pageMatch[1]);
        const msgId = messageIdFromSearch(parsed.search) ?? parsed.searchParams.get("m");
        const replyId = replyIdFromSearch(parsed.search);
        const rowId = parsed.searchParams.get("row");
        void navigatePage(pageId, msgId, replyId).then(() => {
          if (rowId) usePageOpening.getState().openPage(rowId, narrow ? "full" : "side");
        }).catch((err) => useAppStore.getState().setSyncStatus("error", errorMessage(err)));
      }
    } catch {
      navigateInbox();
    }
  }, [narrow, navigateInbox, navigatePage, navigateTasks]);

  // Report live client presence/activity over WorkspaceChannel so push dispatch suppresses or delays
  // pushes when the user is already active in the app (`Backend.Notifications.ClientActivity`).
  React.useEffect(() => {
    if (!auth.token || !data?.workspace.id) return;
    let lastActiveAt = Date.now();
    let lastSentAt = 0;
    const platform = getMobilePushPlatform() ?? "web";

    const currentResourceId = (): string | null => {
      if (isInboxRoute(route) || isTasksRoute(route)) return null;
      const agent = agentsRoute(route);
      if (agent && agent.kind === "session") return agent.sessionId;
      return shownPageId.current;
    };

    const emit = (force = false) => {
      const now = Date.now();
      if (!force && now - lastSentAt < 10_000) return;
      lastSentAt = now;
      sendClientActivity({
        deviceId: useAppStore.getState().auth.deviceId,
        platform,
        visible: document.visibilityState === "visible",
        activeResourceId: currentResourceId(),
        lastActiveAt,
      });
    };

    const onActivity = () => {
      lastActiveAt = Date.now();
      emit(false);
    };
    const onVisibility = () => {
      if (document.visibilityState === "visible") lastActiveAt = Date.now();
      emit(true);
    };

    emit(true);
    window.addEventListener("pointerdown", onActivity, { passive: true });
    window.addEventListener("keydown", onActivity, { passive: true });
    window.addEventListener("focus", onVisibility);
    document.addEventListener("visibilitychange", onVisibility);
    const interval = window.setInterval(() => emit(true), 45_000);

    return () => {
      window.removeEventListener("pointerdown", onActivity);
      window.removeEventListener("keydown", onActivity);
      window.removeEventListener("focus", onVisibility);
      document.removeEventListener("visibilitychange", onVisibility);
      window.clearInterval(interval);
    };
  }, [auth.token, data?.workspace.id, route, sync.activePageId]);

  // Handle Service Worker notification clicks & Capacitor mobile push wakeups.
  React.useEffect(() => {
    if (!auth.token || !data?.workspace.id) return;
    const onSwMessage = (event: MessageEvent) => {
      const payload = event.data as { type?: string; targetUrl?: string } | null;
      if (payload?.type === "draftet:notification-click" && typeof payload.targetUrl === "string") {
        navigateNotificationTarget(payload.targetUrl);
      }
    };
    if ("serviceWorker" in navigator) {
      navigator.serviceWorker.addEventListener("message", onSwMessage);
    }
    let cleanupMobile: (() => void) | null = null;
    let cancelled = false;
    void setupMobilePushWakeup(navigateNotificationTarget).then((fn) => {
      if (cancelled) fn();
      else cleanupMobile = fn;
    });
    return () => {
      cancelled = true;
      if ("serviceWorker" in navigator) {
        navigator.serviceWorker.removeEventListener("message", onSwMessage);
      }
      cleanupMobile?.();
    };
  }, [auth.token, data?.workspace.id, navigateNotificationTarget]);

  // A phone has no room beside or over the page: everything opens as the page.
  React.useEffect(() => {
    if (narrow && pageOpeningTarget && pageOpeningTarget.mode !== "full") setPageOpenMode("full");
  }, [narrow, pageOpeningTarget, setPageOpenMode]);

  React.useEffect(() => {
    if (!pageOpeningTarget || pageOpeningTarget.mode !== "full") return;
    void navigatePage(pageOpeningTarget.pageId).catch((err) => {
      useAppStore.getState().setSyncStatus("error", errorMessage(err));
    });
  }, [navigatePage, pageOpeningTarget?.mode, pageOpeningTarget?.pageId]);

  React.useEffect(() => {
    if (!pageOpeningTarget) {
      setPeekData(null);
      setPeekError(null);
      setPeekLoading(false);
      return;
    }
    if (pageOpeningTarget.mode === "full") return;

    let active = true;
    setPeekData(null);
    setPeekError(null);
    setPeekLoading(true);

    void pageService.loadCachedPage(pageOpeningTarget.pageId).then((cached) => {
      if (!active || cached?.root.id !== pageOpeningTarget.pageId) return;
      setPeekData(cached);
      setPeekLoading(false);
    });

    void syncService.openPageInBackground(pageOpeningTarget.pageId)
      .then(async (snapshot) => {
        if (!snapshot) throw new Error("Page is not available offline");
        if (!active) return;
        setPeekData(snapshot);
        await refreshSidebar(snapshot);
      })
      .catch((err) => {
        if (active) setPeekError(errorMessage(err));
      })
      .finally(() => {
        if (active) setPeekLoading(false);
      });

    return () => { active = false; };
  }, [pageOpeningTarget?.requestId, refreshSidebar]);

  React.useEffect(() => {
    if (!auth.token || !peekData) return;

    return subscribePageChannel(auth.token, peekData.root.id, {
      onBlocksChanged: async (event) => {
        if (event.workspaceId !== peekData.workspace.id || event.pageId !== peekData.root.id) return;
        try {
          await syncService.applyRemoteChange(peekData.root.id, event);
          setPeekData(await pageService.loadCachedPage(peekData.root.id));
        } catch (err) {
          setPeekError(errorMessage(err));
        }
      },
    });
  }, [auth.token, peekData?.root.id, peekData?.workspace.id]);

  async function switchAccount(userId: string) {
    if (userId === auth.activeWorkspaceUserId) return;
    disconnectRealtime();
    setData(null);
    setSidebarSections([]);
    setSidebarBlocks([]);
    await authService.switchAccount(userId);
  }

  async function switchWorkspace(userId: string, workspaceId: string) {
    if (userId === auth.activeWorkspaceUserId && workspaceId === data?.workspace.id) return;

    disconnectRealtime();
    setPending(true);
    setData(null);
    setSidebarSections([]);
    setSidebarBlocks([]);

    try {
      if (userId !== auth.activeWorkspaceUserId) {
        await authService.switchAccount(userId);
      }

      const snapshot = await syncService.openInitialPage(workspaceId);
      setData(snapshot);
      await refreshSidebar(snapshot);
    } finally {
      setPending(false);
    }
  }

  async function logout() {
    // What only this device has: asked before it goes.
    const count = await unsentService.count().catch(() => 0);
    if (count > 0) return setSigningOut(count);
    // Checked again as it goes: what was saved in between stays.
    await signOut(false);
  }

  async function signOut(discardUnsent: boolean) {
    setSigningOut(null);
    disconnectRealtime();
    setData(null);
    setSidebarSections([]);
    setSidebarBlocks([]);
    await authService.logout({ discardUnsent });
  }

  async function submitAuth(
    mode: "login" | "register",
    values: {
      name: string;
      workspace: string;
      workspaceName: string;
      workspaceSlug: string;
      email: string;
      password: string;
    },
  ) {
    if (mode === "login") {
      await authService.login(values.workspace, values.email, values.password);
    } else {
      await authService.register(
        values.workspaceName,
        values.workspaceSlug,
        values.name || "User",
        values.email,
        values.password,
      );
    }
  }

  function finishAuth() {
    setData(null);
    setSidebarSections([]);
    setSidebarBlocks([]);
    setShowAuth(false);
  }

  async function createPage(target: SpaceTarget) {
    if (!data) return;

    setPending(true);
    try {
      const result = await pageService.createTopLevelPage(data, target);
      pushPath(`/p/${encodeURIComponent(result.pageId)}`);
      setRoute(`/p/${encodeURIComponent(result.pageId)}`);
      await openPage(result.pageId);
    } finally {
      setPending(false);
    }
  }

  async function createTable(target: SpaceTarget) {
    if (!data) return;

    setPending(true);
    try {
      const result = await pageService.createTopLevelTable(data, target);
      pushPath(`/p/${encodeURIComponent(result.pageId)}`);
      setRoute(`/p/${encodeURIComponent(result.pageId)}`);
      await openPage(result.pageId);
    } finally {
      setPending(false);
    }
  }

  async function createConversation(target: SpaceTarget, type: "conversation" | "agent" | "app" = "conversation") {
    if (!data) return;

    setPending(true);
    try {
      const result = type === "agent"
        ? await pageService.createTopLevelAgent(data, target)
        : type === "app"
          ? await pageService.createTopLevelApp(data, target)
          : await pageService.createTopLevelConversation(data, target);
      pushPath(`/p/${encodeURIComponent(result.pageId)}`);
      setRoute(`/p/${encodeURIComponent(result.pageId)}`);
      await openPage(result.pageId);
    } finally {
      setPending(false);
    }
  }

  async function createChildPage(parent: StoredBlock, type: ChildType = "page") {
    if (!data) return;

    setPending(true);
    try {
      const result = await pageService.createChildPage(data, parent, type);
      pushPath(`/p/${encodeURIComponent(result.pageId)}`);
      setRoute(`/p/${encodeURIComponent(result.pageId)}`);
      await openPage(result.pageId);
    } finally {
      setPending(false);
    }
  }

  // Local edits run in order (`submitLocalTransaction`): nothing else has to wait for them.
  async function runEdit(edit: () => Promise<LocalSnapshot | null>) {
    setData(await edit());
  }

  async function createBlock(text: string, type: BlockType): Promise<string | null> {
    if (!data) return null;
    const result = await pageService.createBlock(data, text, type);
    setData(result.snapshot);
    return result.blockId;
  }

  async function createBlockAfter(block: StoredBlock, text: string, type: BlockType): Promise<string | null> {
    if (!data) return null;
    const result = await pageService.createBlockAfter(data, block, text, type);
    setData(result.snapshot);
    return result.blockId;
  }

  // Not `runEdit`: saving mustn't mark the page pending, which would end editing while typing.
  async function saveText(blockId: string) {
    if (!data) return;
    const snapshot = await pageService.saveLiveText(data, blockId);
    if (snapshot) setData(snapshot);
  }

  async function runBlockTextCommand(command: BlockTextCommand) {
    if (!data) return null;
    const { snapshot, focus } = await pageService.runBlockTextCommand(data, command);
    if (snapshot) setData(snapshot);
    return focus;
  }

  async function renameConversationTitle(value: string) {
    if (!data || (data.root.type !== "conversation" && data.root.type !== "agent" && data.root.type !== "app") || value === data.root.text) return;
    const snapshot = await pageService.updateText(data, data.root.id, value);
    setData(snapshot);
    await refreshSidebar(snapshot);
  }

  async function deleteCurrentPage() {
    if (data) await deletePage(data.root);
  }

  /** Deletes a page; when it's the one shown, opens its parent or another page of the sidebar. */
  async function deletePage(page: StoredBlock) {
    if (!data) return;

    const shown = page.id === data.root.id;
    const fallbackId = page.parentId ?? sidebarSections.flatMap((section) => section.items).find((item) => item.pageBlockId !== page.id)?.pageBlockId;
    if (shown && !fallbackId) return;
    const sidebarItemId = sidebarItemIdForPage(page.id, sidebarSections);
    let snapshot = await pageService.deletePage(data, page, sidebarItemId);
    // A deleted page leaves Favorites too.
    const favorite = sidebarSections.find((section) => section.kind === "favorites")?.items.find((item) => item.pageBlockId === page.id);
    if (favorite && snapshot) snapshot = await pageService.removeSidebarItem(snapshot, favorite.id);
    if (shown && fallbackId) {
      pushPath(`/p/${encodeURIComponent(fallbackId)}`);
      setRoute(`/p/${encodeURIComponent(fallbackId)}`);
      await openPage(fallbackId);
    } else {
      setData(snapshot);
      await refreshSidebar(snapshot);
    }
  }

  async function changeType(block: StoredBlock, type: BlockType) {
    if (!data || type === block.type) return;
    await runEdit(() => pageService.changeType(data, block.id, type));
  }

  async function toggleTodo(block: StoredBlock) {
    if (!data) return;
    await runEdit(() => pageService.toggleTodo(data, block.id, block.properties));
  }

  async function updateProperties(block: StoredBlock, properties: Record<string, unknown>) {
    if (!data) return;
    await runEdit(() => pageService.updateProperties(data, block.id, properties));
  }

  async function deleteBlock(block: StoredBlock) {
    if (!data || !block.parentId) return;
    const parentId = block.parentId;
    await runEdit(() => pageService.deleteBlock(data, block.id, parentId));
  }

  async function deleteBlocks(blocks: StoredBlock[]) {
    if (!data) return;
    await runEdit(() => pageService.deleteBlocks(data, blocks));
  }

  async function moveBlocks(blocks: StoredBlock[], target: StoredBlock, position: "before" | "after") {
    if (!data) return;
    setData(await pageService.moveBlocks(data, blocks, target, position));
  }

  async function moveSidebarItems(itemIds: string[]) {
    if (!data) return;
    const currentSection = sidebarSections.find((section) => {
      const ids = section.items.map((item) => item.id);
      return ids.length === itemIds.length && ids.every((id) => itemIds.includes(id));
    });
    if (currentSection && currentSection.items.every((item, index) => item.id === itemIds[index])) return;

    const snapshot = await pageService.moveSidebarItem(data, itemIds);
    setData(snapshot);
    await refreshSidebar(snapshot);
  }

  async function changeSidebarLayout(layout: SidebarLayout) {
    if (!data) return;
    setSidebarLayout(layout);
    const snapshot = await pageService.setSidebarLayout(data, layout);
    setData(snapshot);
    await refreshSidebar(snapshot);
  }

  async function removeSidebarItem(itemId: string) {
    if (!data) return;
    const snapshot = await pageService.removeSidebarItem(data, itemId);
    setData(snapshot);
    await refreshSidebar(snapshot);
  }

  const favoriteItems = sidebarSections.find((section) => section.kind === "favorites")?.items ?? [];
  const favoriteItem = favoriteItems.find((item) => item.pageBlockId === data?.root.id) ?? null;

  async function toggleFavorite(pageId: string) {
    if (!data) return;
    const item = favoriteItems.find((candidate) => candidate.pageBlockId === pageId);
    if (item) return removeSidebarItem(item.id);
    const snapshot = await pageService.addFavorite(data, pageId, favoriteItems.length);
    setData(snapshot);
    await refreshSidebar(snapshot);
  }

  async function moveSidebarPage(
    page: StoredBlock,
    target: StoredBlock,
    position: "before" | "after" | "inside",
    sourceSidebarItemId: string | null,
    targetSidebarItemId: string | null,
    targetSidebarItemIds: string[],
  ) {
    if (!data) return;
    const snapshot = await pageService.movePageInTree(data, page, target, position, sourceSidebarItemId, targetSidebarItemId, targetSidebarItemIds);
    setData(snapshot);
    await refreshSidebar(snapshot);
  }

  const sidebarHandlers = useStableHandlers({
    onAddAccount: () => setShowAuth(true),
    onCreateChildPage: createChildPage,
    onCreateConversation: (target: SpaceTarget) => createConversation(target),
    onCreateAgent: (target: SpaceTarget) => createConversation(target, "agent"),
    onCreateApp: (target: SpaceTarget) => createConversation(target, "app"),
    onCreateTable: createTable,
    onCreateTask: () => setCreateTaskOpen(true),
    onCreatePage: createPage,
    onLogout: logout,
    onOpenSearch: () => setSearchOpen(true),
    onOpenSettings: () => {
      setSettingsInitialPage(undefined);
      setSettingsInitialSpaceId(undefined);
      setSettingsOpen(true);
    },
    onOpenSpaceSettings: (spaceId: string) => {
      setSettingsInitialPage("spaces");
      setSettingsInitialSpaceId(spaceId);
      setSettingsOpen(true);
    },
    onOpenTrash: () => setTrashOpen(true),
    onNavigatePage: navigatePage,
    onNavigateInbox: () => navigateInbox(),
    onNavigateTasks: () => navigateTasks(),
    onNavigateAgents: () => agentNavigation.openAgents(),
    onChangeLayout: changeSidebarLayout,
    onMoveSidebarItems: moveSidebarItems,
    onMoveSidebarPage: moveSidebarPage,
    onRemoveSidebarItem: removeSidebarItem,
    onDeletePage: (page: StoredBlock) => void deletePage(page).catch((err) => useAppStore.getState().setSyncStatus("error", errorMessage(err))),
    onToggleFavorite: (page: StoredBlock) => void toggleFavorite(page.id).catch((err) => useAppStore.getState().setSyncStatus("error", errorMessage(err))),
    onSwitchAccount: switchAccount,
    onSwitchWorkspace: switchWorkspace,
  });

  const dataRef = React.useRef(data);
  dataRef.current = data;

  React.useEffect(() => {
    function onKeyDown(event: KeyboardEvent) {
      if ((event.metaKey || event.ctrlKey) && !event.altKey && !event.shiftKey) {
        const key = event.key.toLowerCase();
        const currentData = dataRef.current;
        if (key === "k" && currentData) {
          event.preventDefault();
          setSearchOpen((open) => !open);
          return;
        }
        if (key === "j") {
          if (useAgentStore.getState().agents.length === 0) return;
          event.preventDefault();
          useAgentStore.getState().togglePanel(currentData?.root.id ?? null);
        }
      }
    }
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, []);

  const showAgentPanel =
    agentPanelOpen && !!data && !agentsRoute(route) && data.root.type !== "agent";

  if (authCallbackPending) return <main className="loading">Completing single sign-on...</main>;
  if (route === OAUTH_AUTHORIZE_PATH) {
    if (!auth.token || showAuth) return <AuthScreen initialError={authCallbackError} onDone={finishAuth} onSubmit={submitAuth} />;
    return <OAuthAuthorize onSwitchAccount={switchAccount} onAddAccount={() => setShowAuth(true)} />;
  }
  if (route === APP_OAUTH_AUTHORIZE_PATH) {
    if (!auth.token || showAuth) return <AuthScreen initialError={authCallbackError} onDone={finishAuth} onSubmit={submitAuth} />;
    return <AppOAuthAuthorize />;
  }
  if (route === CLI_AUTHORIZE_PATH) {
    if (!auth.token || showAuth) return <AuthScreen initialError={authCallbackError} onDone={finishAuth} onSubmit={submitAuth} />;
    return <CliAuthorize onSwitchAccount={switchAccount} onAddAccount={() => setShowAuth(true)} />;
  }
  if (showAuth) return <AuthScreen initialError={authCallbackError} onDone={finishAuth} onSubmit={submitAuth} />;

  if (!data) {
    if (!auth.token) {
      if (restoring) return <main className="loading">{sync.storageStatus}</main>;
      return <AuthScreen initialError={authCallbackError} onSubmit={submitAuth} />;
    }
    return <main className="loading">{sync.lastError || sync.storageStatus}</main>;
  }

  return (
    <main
      className="app-shell"
      data-agent-panel={showAgentPanel || undefined}
      data-screen={narrow ? (homeOpen ? "home" : "page") : undefined}
      data-panel-closed={sidebarState.panelClosed || undefined}
      data-rail-hidden={sidebarState.railHidden || undefined}
    >
      <Sidebar
        accounts={auth.accounts}
        activePageId={sync.activePageId}
        activeWorkspaceUserId={auth.activeWorkspaceUserId}
        activeWorkspaceId={data.workspace.id}
        activeInbox={isInboxRoute(route)}
        activeTasks={isTasksRoute(route)}
        activeAgentsPath={agentsRoute(route) ? route : null}
        pageBlocks={sidebarBlocks}
        pending={pending}
        sections={shownSections}
        layout={sidebarLayout}
        workspaces={auth.workspaces}
        workspaceName={data.workspace.name}
        panelClosed={sidebarState.panelClosed}
        railHidden={sidebarState.railHidden}
        onTogglePanel={narrow ? undefined : sidebarState.togglePanel}
        onToggleRail={narrow ? undefined : sidebarState.toggleRail}
        {...sidebarHandlers}
      />

      <section className="content-shell">
        {isInboxRoute(route) ? (
          <InboxScreen
            narrow={narrow}
            onOpenHome={narrow ? openHome : undefined}
            onNavigateTarget={(targetUrl) => navigateNotificationTarget(targetUrl)}
            onOpenNotificationSettings={() => {
              setSettingsInitialPage("notifications");
              setSettingsOpen(true);
            }}
          />
        ) : isTasksRoute(route) ? (
          <TasksScreen
            data={data}
            narrow={narrow}
            activeViewId={taskViewIdFromRoute(route)}
            onSelectView={(viewId) => navigateTasks(viewId)}
            onOpenHome={narrow ? openHome : undefined}
          />
        ) : agentsRoute(route) ? (
          <AgentsScreen route={agentsRoute(route)!} navigation={agentNavigation} />
        ) : pageIsLoading ? (
          <div className="page-loading">Loading page...</div>
        ) : <>
          <Topbar
          canDeletePage={hasCapability(access.resources[data.root.id], "delete_content")}
          canEditPage={hasCapability(access.resources[data.root.id], "edit_content")}
          canManagePage={hasCapability(access.resources[data.root.id], "manage_resource")}
          canManagePagePermissions={hasCapability(access.resources[data.root.id], "manage_resource_permissions")}
          canSharePage={hasCapability(access.resources[data.root.id], "share_resource")}
          data={data}
          isConversation={data.root.type === "conversation" || data.root.type === "agent"}
          keptOffline={keptOffline}
          favorite={favoriteItem !== null}
          onToggleFavorite={() => void toggleFavorite(data.root.id).catch((err) => useAppStore.getState().setSyncStatus("error", errorMessage(err)))}
          fullWidth={data.root.properties.fullWidth === true}
          onToggleFullWidth={() => {
            void updateProperties(data.root, { ...data.root.properties, fullWidth: data.root.properties.fullWidth !== true });
          }}
          workspaceName={data.workspace.name}
          pageTitle={data.root.text}
          onDeletePage={deleteCurrentPage}
          onNavigatePage={(pageId) => {
            void navigatePage(pageId).catch((err) => useAppStore.getState().setSyncStatus("error", errorMessage(err)));
          }}
          onRenameTitle={renameConversationTitle}
          onRestored={() => {
            const pageId = data.root.id;
            void syncService.syncPage(pageId).then(async () => setData(await pageService.loadCachedPage(pageId)));
          }}
          onToggleKeptOffline={() => {
            const pageId = data.root.id;
            setKeptOffline(!keptOffline);
            void pageSyncService
              .setKeptOffline(data.workspace.id, pageId, !keptOffline)
              .catch((err) => useAppStore.getState().setSyncStatus("error", errorMessage(err)));
          }}
          onWorkspaceClick={() => navigatePage(data.root.id)}
          onOpenHome={narrow ? openHome : undefined}
        />
        {data.root.type === "agent" ? (
          <AgentPage
            blockId={data.root.id}
            workspaceId={data.workspace.id}
            canEdit={hasCapability(access.resources[data.root.id], "edit_content")}
            canManage={hasCapability(access.resources[data.root.id], "manage_resource")}
            navigation={agentNavigation}
            onRenameTitle={renameConversationTitle}
          />
        ) : data.root.type === "app" ? (
          <AppPage
            block={data.root}
            workspaceId={data.workspace.id}
            canEdit={hasCapability(access.resources[data.root.id], "edit_content")}
            onRenameTitle={renameConversationTitle}
            onUpdateIcon={(icon) => updateProperties(data.root, { ...data.root.properties, icon })}
          />
        ) : data.root.type === "conversation" ? (
          <ConversationView
            canDeleteAnyMessage={hasCapability(access.resources[data.root.id], "manage_messages")}
            canDeleteOwnMessage={hasCapability(access.resources[data.root.id], "delete_own_message")}
            canPost={hasCapability(access.resources[data.root.id], "post")}
            data={data}
            initialMessageId={targetMessageId}
            initialReplyId={targetReplyId}
            token={auth.token ?? ""}
            onClearInitialMessage={() => {
              setTargetMessageId(null);
              setTargetReplyId(null);
            }}
            onNavigateHref={navigateInternalHref}
          />
        ) : (
          <Editor
            data={data}
            editable={hasCapability(access.resources[data.root.id], "edit_content") && !sync.mergingPageIds.includes(data.root.id)}
            lastError={sync.lastError}
            pending={pending}
            onChangeType={changeType}
            onCreateBlock={createBlock}
            onCreateBlockAfter={createBlockAfter}
            onDeleteBlock={deleteBlock}
            onDeleteBlocks={deleteBlocks}
            onMoveBlocks={moveBlocks}
            onToggleTodo={toggleTodo}
            onUpdateProperties={updateProperties}
            onSaveText={saveText}
            onBlockTextCommand={runBlockTextCommand}
            onEdit={runEdit}
          />
        )}
        </>}
      </section>

      {showAgentPanel && data && (
        <PageAgentPanel
          currentPage={
            !isInboxRoute(route) && !isTasksRoute(route) && !pageIsLoading && (data.root.type === "page" || data.root.type === "table" || data.root.type === "app")
              ? {
                  id: data.root.id,
                  title: data.root.text || "Untitled",
                  type: data.root.type,
                  blocks: data.blocks,
                  canEdit: hasCapability(access.resources[data.root.id], "edit_content"),
                }
              : null
          }
        />
      )}

      {pageOpeningTarget && pageOpeningTarget.mode !== "full" && (
        <PagePeek
          error={peekError}
          loading={peekLoading}
          mode={pageOpeningTarget.mode}
          pageTitle={peekData?.root.text ?? ""}
          onClose={closeOpenedPage}
          onModeChange={setPageOpenMode}
        >
          {peekData?.root.type === "agent" ? (
            <AgentPage
              blockId={peekData.root.id}
              workspaceId={peekData.workspace.id}
              canEdit={hasCapability(access.resources[peekData.root.id], "edit_content")}
              canManage={hasCapability(access.resources[peekData.root.id], "manage_resource")}
              navigation={agentNavigation}
            />
          ) : peekData?.root.type === "conversation" ? (
            <ConversationView
              canDeleteAnyMessage={hasCapability(access.resources[peekData.root.id], "manage_messages")}
              canDeleteOwnMessage={hasCapability(access.resources[peekData.root.id], "delete_own_message")}
              canPost={hasCapability(access.resources[peekData.root.id], "post")}
              data={peekData}
              token={auth.token ?? ""}
              onNavigateHref={navigateInternalHref}
            />
          ) : peekData ? (
            <PeekPageEditor data={peekData} onChange={setPeekData} />
          ) : null}
        </PagePeek>
      )}
      {createTaskOpen && (
        <CreateTaskModal
          data={data}
          onClose={() => setCreateTaskOpen(false)}
          onOpenTask={(taskId) => usePageOpening.getState().openPage(taskId, "side")}
        />
      )}
      {searchOpen && (
        <SearchModal
          workspaceId={data.workspace.id}
          sidebarBlocks={sidebarBlocks}
          onClose={() => setSearchOpen(false)}
          onSelect={({ resourceId, messageId, replyId }) => {
            void navigatePage(resourceId, messageId, replyId).catch((err) =>
              useAppStore.getState().setSyncStatus("error", errorMessage(err)),
            );
          }}
        />
      )}
      {settingsOpen && <SettingsModal
        data={data}
        initialPage={settingsInitialPage}
        initialSpaceId={settingsInitialSpaceId}
        onNavigate={(resourceId) => {
          setSettingsOpen(false);
          setSettingsInitialSpaceId(undefined);
          void navigatePage(resourceId).catch((err) => useAppStore.getState().setSyncStatus("error", errorMessage(err)));
        }}
        onOpenTrash={() => {
          setSettingsOpen(false);
          setSettingsInitialSpaceId(undefined);
          setTrashOpen(true);
        }}
        onClose={() => {
          setSettingsOpen(false);
          setSettingsInitialSpaceId(undefined);
          void syncSections(data).catch(() => undefined);
        }}
      />}
      {trashOpen && (
        <TrashModal
          workspaceId={data.workspace.id}
          onClose={() => setTrashOpen(false)}
          onNavigate={(resourceId) => {
            setTrashOpen(false);
            void navigatePage(resourceId).catch((err) => useAppStore.getState().setSyncStatus("error", errorMessage(err)));
          }}
          onRestored={(restored) => {
            void pageSyncService.resume().then(() => syncSections(data)).catch(() => undefined);
            if (restored.kind === "row" && restored.tableId) {
              window.dispatchEvent(new CustomEvent("table_changed", { detail: { tableId: restored.tableId, rowIds: [restored.id] } }));
            }
          }}
        />
      )}
      {unsavedOpen && <UnsavedChangesModal data={data} onClose={() => useUnsentStore.getState().set({ open: false })} />}
      {signingOut !== null && <SignOutDialog count={signingOut} onCancel={() => setSigningOut(null)} onSignOut={(discard) => void signOut(discard)} />}
      {sync.notice && (
        <div className="sync-notice" role="status">
          <span>{sync.notice.message}</span>
          {sync.notice.unsaved && (
            <button
              type="button"
              className="sync-notice-link"
              onClick={() => {
                useAppStore.getState().dismissNotice();
                useUnsentStore.getState().set({ open: true });
              }}
            >
              Show
            </button>
          )}
          <button type="button" aria-label="Dismiss" onClick={() => useAppStore.getState().dismissNotice()}>
            <AppIcon icon={appIcons.close} size={16} />
          </button>
        </div>
      )}
    </main>
  );
}

const overlaySelector = [
  '[role="dialog"]',
  '[role="menu"]:not([aria-hidden="true"])',
  ".block-type-menu",
  ".table-option-picker",
  ".table-person-picker",
  ".table-column-menu",
  ".table-field-create-menu",
  ".table-properties-menu",
  ".format-toolbar",
].join(",");

/**
 * Closes the dialog or menu shown over the page, as Escape or a tap beside it would; false when
 * nothing is open.
 */
function closeOverlay(): boolean {
  const overlays = [...document.querySelectorAll<HTMLElement>(overlaySelector)].filter((overlay) => overlay.getClientRects().length > 0);
  if (overlays.length === 0) return false;
  const target = document.activeElement ?? document.body;
  target.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
  for (const overlay of overlays) {
    overlay.parentElement?.dispatchEvent(new PointerEvent("pointerdown", { bubbles: true }));
  }
  document.body.dispatchEvent(new PointerEvent("pointerdown", { bubbles: true }));
  return true;
}

function ssoErrorMessage(reason: string): string {
  if (reason === "email_not_verified") return "Your identity provider did not verify your email address.";
  if (reason === "oidc_session_missing") return "The OIDC login session expired or its cookie was not returned. Please start the login again.";
  if (reason === "oidc_state_mismatch") return "The OIDC login response did not match the login session. Please start the login again.";
  if (reason === "oidc_provider_error") return "The identity provider rejected the login request.";
  if (reason === "oidc_response_invalid") return "The identity provider returned a response that could not be validated.";
  if (reason === "not_provisioned") return "Your account has not been provisioned for this workspace.";
  if (reason === "inactive_user") return "Your workspace account is suspended or removed.";
  if (reason === "auth_time_expired") return "Your identity provider session is too old for this workspace's policy. Please sign in again.";
  return "Single sign-on failed.";
}

function PeekPageEditor({ data, onChange }: { data: LocalSnapshot; onChange: (snapshot: LocalSnapshot | null) => void }) {
  const editable = useAppStore(
    (state) =>
      hasCapability(state.authorization.access.resources[data.root.id], "edit_content") && !state.sync.mergingPageIds.includes(data.root.id),
  );
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  async function runEdit(edit: () => Promise<LocalSnapshot | null>): Promise<void> {
    setError(null);
    try {
      onChange(await edit());
    } catch (err) {
      setError(errorMessage(err));
    }
  }

  async function createBlock(text: string, type: BlockType): Promise<string | null> {
    const result = await pageService.createBlock(data, text, type);
    onChange(result.snapshot);
    return result.blockId;
  }

  async function createBlockAfter(block: StoredBlock, text: string, type: BlockType): Promise<string | null> {
    const result = await pageService.createBlockAfter(data, block, text, type);
    onChange(result.snapshot);
    return result.blockId;
  }

  return (
    <Editor
      data={data}
      editable={editable}
      lastError={error}
      pending={pending}
      onChangeType={(block, type) => {
        if (type !== block.type) void runEdit(() => pageService.changeType(data, block.id, type));
      }}
      onCreateBlock={createBlock}
      onCreateBlockAfter={createBlockAfter}
      onDeleteBlock={(block) => block.parentId ? runEdit(() => pageService.deleteBlock(data, block.id, block.parentId!)) : Promise.resolve()}
      onDeleteBlocks={(blocks) => runEdit(() => pageService.deleteBlocks(data, blocks))}
      onMoveBlocks={(blocks, target, position) => void runEdit(() => pageService.moveBlocks(data, blocks, target, position))}
      onToggleTodo={(block) => void runEdit(() => pageService.toggleTodo(data, block.id, block.properties))}
      onUpdateProperties={(block, properties) => runEdit(() => pageService.updateProperties(data, block.id, properties))}
      onSaveText={async (blockId) => {
        const snapshot = await pageService.saveLiveText(data, blockId);
        if (snapshot) onChange(snapshot);
      }}
      onBlockTextCommand={async (command) => {
        const { snapshot, focus } = await pageService.runBlockTextCommand(data, command);
        if (snapshot) onChange(snapshot);
        return focus;
      }}
      onEdit={runEdit}
    />
  );
}

function checkConnectionNow(): void {
  checkConnection();
}

function isInboxRoute(pathname: string): boolean {
  return pathname === "/inbox" || pathname.startsWith("/inbox/");
}

function isTasksRoute(pathname: string): boolean {
  return pathname === "/tasks" || pathname.startsWith("/tasks/");
}

function taskViewIdFromRoute(pathname: string): string | null {
  const match = /^\/tasks\/([^/?#]+)$/.exec(pathname);
  if (!match) return null;
  try {
    return decodeURIComponent(match[1]);
  } catch {
    return null;
  }
}

function pageIdFromPath(): string | null {
  const match = window.location.pathname.match(/^\/p\/([^/]+)$/);
  return match ? decodeURIComponent(match[1]) : null;
}

function sidebarItemIdForPage(pageId: string, sections: SidebarSection[]): string | null {
  for (const section of sections) {
    const item = section.items.find((candidate) => candidate.pageBlockId === pageId);
    if (item && !item.id.startsWith("recent:")) return item.id;
  }

  return null;
}

type AppRootElement = HTMLElement & { __appReactRoot?: Root };

const rootElement = document.getElementById("root") as AppRootElement;
const reactRoot = rootElement.__appReactRoot ?? ReactDOM.createRoot(rootElement);
rootElement.__appReactRoot = reactRoot;
reactRoot.render(<App />);
registerOfflineApp();

/** The latest of `handlers`, as functions that stay the same: what gets them doesn't render again. */
function useStableHandlers<T extends Record<string, (...args: never[]) => unknown>>(handlers: T): T {
  const latest = React.useRef(handlers);
  latest.current = handlers;
  return React.useMemo(
    () =>
      Object.fromEntries(
        Object.keys(handlers).map((name) => [name, (...args: never[]) => latest.current[name](...args)]),
      ) as T,
    // The names don't change.
    [],
  );
}
