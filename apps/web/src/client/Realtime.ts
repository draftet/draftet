import { Presence, Socket, type Channel } from "phoenix";
import { Context, Effect, Latch, Layer, Queue, RcMap, Schema, Scope, Stream, SubscriptionRef } from "effect";
import type { Wire } from "protocol-js";
import { AppState } from "./AppState";
import { socketUrl } from "./server";
import { gzipOptions } from "./socketMessages";
import { decode, decodeNow } from "./decode";
import { NotConnected, ServerError, withRequestId, type RequestFailure } from "./errors";
import {
  AgentActivity,
  AgentSessionLive,
  BlocksChangedEvent,
  ConversationJoinResponse,
  CursorEvent,
  TableChangedEvent,
  WorkspaceColors,
  WorkspaceDeliveryEnvelope,
  WorkspaceEvent,
  WorkspaceJoinResponse,
  type ConversationMessage,
  type ConversationSummary,
  type MessageReaction,
  type PagePeer,
  type PeerCursor,
  type ThreadSummary,
  type WorkspaceColor,
} from "./schema";

/** Unread messages per channel when the workspace channel was joined; later events change them. */
export type WorkspaceUnread = Pick<
  Wire<typeof WorkspaceJoinResponse>,
  "unreadByConversation" | "lastReadAtByConversation" | "unreadThrough" | "unreadNotificationsCount"
>;

export type ClientActivityPayload = {
  deviceId: string;
  platform: "web" | "ios" | "android" | "desktop";
  visible: boolean;
  activeResourceId: string | null;
  lastActiveAt: number;
};

export type WorkspaceHandlers = {
  onEvent(event: WorkspaceDeliveryEnvelope): void;
  onResyncRequired(): void;
  /** The workspace's own colors changed. */
  onColorsChanged(colors: WorkspaceColor[]): void;
  /** Each time the channel is joined: at the start and after every reconnect. */
  onConnected(unread: WorkspaceUnread): void;
  /** The connection was lost; the channel rejoins by itself once it's back. */
  onDisconnected(): void;
};

export type PageHandlers = {
  onBlocksChanged(event: BlocksChangedEvent): void;
  onTableChanged?(event: TableChangedEvent): void;
};

/** The reply behind a thread's new summary. */
export type LiveQueryHandlers = { onResult(result: unknown): void; onFailed(reason: string): void };

export type ThreadChange = { type: "message.created" | "message.deleted"; message: ConversationMessage };

export type ConversationHandlers = {
  onMessageCreated(message: ConversationMessage): void;
  onMessageDeleted?(message: ConversationMessage): void;
  onThreadCreated?(conversation: ConversationSummary): void;
  onThreadUpdated?(thread: ThreadSummary, change?: ThreadChange): void;
  onReactionsChanged?(messageId: string, reactions: MessageReaction[]): void;
  /**
   * The conversation's snapshot: when joined, and again (`rejoined`) after the connection or live
   * events were lost. The live events after it follow it, never before.
   */
  onSnapshot(response: ConversationJoinResponse, rejoined: boolean): void;
};

/**
 * What of an open session streams instead of coming as workspace events
 * (`BackendWeb.AgentSessionChannel`): running activities as the agent streams them.
 */
export type AgentSessionHandlers = {
  /** Each time the channel is joined (again after a reconnect): those streaming now. */
  onJoined(live: AgentSessionLive): void;
  onActivity(activity: AgentActivity): void;
};

/** A conversation open in the view, and a thread of it open beside it. */
export type ConversationSlot = "conversation" | "thread";

/**
 * One channel per page for everything that listens to it (a page's change events, its presence),
 * joined once with this tab's presence id and left when the last user releases it.
 */
type PageChannel = {
  channel: Channel;
  peers: SubscriptionRef.SubscriptionRef<PagePeer[]>;
  /** Called when another tab may not have this one's cursor: it came, or this one is back. */
  onNewcomer: Set<() => void>;
};

type WorkspaceResumeState = { sessionId: string; sequence: number };

/**
 * A conversation open in a slot. Its live events come with the workspace channel's; those
 * numbered after the snapshot's `eventCursor` apply to it, and wait while a snapshot is coming.
 */
type ConversationListener = {
  conversationId: string;
  handlers: ConversationHandlers;
  channel: Channel;
  cursor: number | null;
  pending: { sequence: number; event: WorkspaceEvent }[];
  seen: Set<string>;
};

const conversationEventTypes = new Set(["message.created", "message.deleted", "message.reactions_changed", "conversation.created"]);

/** This tab's id on page presence; several tabs of one user show as separate cursors. */
const presenceId = crypto.randomUUID();
const CURSOR_INTERVAL = "80 millis";

/**
 * The socket to the server and its channels (`BackendWeb.UserSocket`): the workspace channel with
 * its live updates and editing requests (`BackendWeb.EditingRequests`), page channels with
 * presence, and the conversations open.
 */
export class Realtime extends Context.Service<Realtime, {
  /** Opens the socket for `token`, closing one for another token. */
  connect(token: string): Effect.Effect<void>;
  readonly disconnect: Effect.Effect<void>;
  /**
   * Checks that the socket still reaches the server: a heartbeat it must answer within
   * `timeoutMs`, or the connection is closed as broken and reconnects (`onDisconnected`, then
   * `onConnected`). The browser's online state isn't trusted: its offline switches and events
   * don't close open sockets, and can be wrong either way. Disconnected, it tries to connect now.
   */
  checkConnection(timeoutMs?: number): Effect.Effect<void>;
  /** Joins the workspace channel until the scope closes. */
  workspace(token: string, workspaceId: string, handlers: WorkspaceHandlers): Effect.Effect<void, never, Scope.Scope>;
  /** Whether the workspace channel was started; before that, requests go over HTTP. */
  readonly workspaceStarted: Effect.Effect<boolean>;
  sendClientActivity(payload: ClientActivityPayload): Effect.Effect<void>;
  setWorkspaceEventBoundary(workspaceId: string, sequence: number): Effect.Effect<void>;
  /**
   * The pages this device keeps besides the workspace's structure; the workspace channel sends
   * their changes too (`Backend.PageSync`).
   */
  keepPages(pageIds: string[]): Effect.Effect<void>;
  /**
   * Sends a request over the workspace channel and decodes the answer. Waits up to
   * `joinTimeoutMs` for the channel to be joined, as while the app starts. A forbidden one
   * reloads permissions.
   */
  request<S extends Schema.Decoder<unknown>>(
    event: string,
    payload: object,
    schema: S,
    options?: { timeoutMs?: number; joinTimeoutMs?: number },
  ): Effect.Effect<Wire<S>, RequestFailure>;
  /**
   * A live table query (`Backend.LiveQueries`) until the scope closes: `onResult` gets its rows
   * now and whenever a write may have changed them, `onFailed` why it can't run. It's sent
   * again whenever the workspace channel joins.
   */
  liveQuery(id: string, query: object, handlers: LiveQueryHandlers): Effect.Effect<void, never, Scope.Scope>;
  /**
   * Completes once the live queries show every write this tab sent before: after the server's
   * next transition (`Backend.LiveQueries.sync/3`), whose results come first. At once when
   * there are no live queries; while the channel is down, once it's back and has answered.
   */
  readonly syncLiveQueries: Effect.Effect<void>;
  /** Whether this device submitted the transaction, so its change is already applied locally. */
  isOwnTransaction(clientTransactionId: string | null | undefined): boolean;
  rememberAcceptedClientTransactionId(clientTransactionId: string): Effect.Effect<void>;
  /** Listens to a page's block and table changes until the scope closes. */
  pageEvents(token: string, pageId: string, handlers: PageHandlers): Effect.Effect<void, never, Scope.Scope>;
  /**
   * Joins the page's presence until the scope closes: `onPeers` gets the other tabs on the page
   * whenever they or their cursors change. `sendCursor` shares this tab's cursor while
   * there are others, at most every 80 ms.
   */
  presence(
    token: string,
    pageId: string,
    onPeers: (peers: PagePeer[]) => void,
  ): Effect.Effect<{ sendCursor(cursor: PeerCursor | null): void }, never, Scope.Scope>;
  /** Opens a conversation in `slot`, replacing the one there. */
  joinConversation(
    slot: ConversationSlot,
    token: string,
    conversationId: string,
    handlers: ConversationHandlers,
  ): Effect.Effect<ConversationJoinResponse, RequestFailure>;
  /** A request on the conversation open in `slot`; `failure` describes what failed. */
  pushConversation<S extends Schema.Decoder<unknown>>(
    slot: ConversationSlot,
    event: string,
    payload: object,
    schema: S,
    failure: string,
  ): Effect.Effect<Wire<S>, RequestFailure>;
  readonly leaveConversations: Effect.Effect<void>;
  /** Follows an agent session's activity until the scope closes. */
  agentSession(token: string, sessionId: string, handlers: AgentSessionHandlers): Effect.Effect<void, never, Scope.Scope>;
}>()("web/client/Realtime") {
  static readonly layer = Layer.effect(
    Realtime,
    Effect.gen(function* () {
      const { app } = yield* AppState;
      let socket: Socket | null = null;
      let socketToken: string | null = null;
      let checkingConnection = false;
      let workspaceChannel: Channel | null = null;
      const conversations: Record<ConversationSlot, ConversationListener | null> = { conversation: null, thread: null };
      /** Open while the workspace channel is joined; requests wait for it. */
      const joined = Latch.makeUnsafe(false);
      const acceptedClientTransactionIds = new Set<string>();
      const workspaceEventBoundaries = new Map<string, number>();

      const pages = yield* RcMap.make({
        lookup: (pageId: string) =>
          Effect.acquireRelease(
            Effect.gen(function* () {
              const channel = socket!.channel(`page:${pageId}`, { presenceId });
              const peers = yield* SubscriptionRef.make<PagePeer[]>([]);
              const cursors = new Map<string, Pick<PagePeer, "blockId" | "anchor" | "head">>();
              const onNewcomer = new Set<() => void>();
              let newcomer = false;
              // On each join; heard before `presence` takes it and syncs.
              channel.on("presence_state", () => {
                newcomer = true;
              });
              const presence = new Presence(channel);
              const update = () => {
                const list = presence
                  // An older server has the cursors in `metas`.
                  .list((id, { metas }: { metas: Omit<PagePeer, "presenceId">[] }) => ({ presenceId: id, ...metas[0], ...cursors.get(id) }))
                  .filter((peer) => peer.presenceId !== presenceId);
                Effect.runSync(SubscriptionRef.set(peers, list));
                return list;
              };
              presence.onJoin((id, current) => {
                if (!current && id !== presenceId) newcomer = true;
              });
              presence.onLeave((id, current) => {
                if (id && current.metas.length === 0) cursors.delete(id);
              });
              presence.onSync(() => {
                if (update().length > 0 && newcomer) for (const share of onNewcomer) share();
                newcomer = false;
              });
              channel.on("cursor", (payload: unknown) => {
                const event = decodeNow(CursorEvent, "cursor", payload);
                if (!event) return;
                const { presenceId: id, ...cursor } = event;
                cursors.set(id, cursor);
                update();
              });
              channel.join();
              return { channel, peers, onNewcomer } satisfies PageChannel;
            }),
            ({ channel }) => Effect.sync(() => channel.leave()),
          ),
      });

      const leaveConversations = Effect.sync(() => {
        conversations.conversation?.channel.leave();
        conversations.thread?.channel.leave();
        conversations.conversation = null;
        conversations.thread = null;
      });

      const applyConversationEvent = ({ conversationId, handlers, seen }: ConversationListener, event: WorkspaceEvent) => {
        if (seen.has(event.id)) return;
        seen.add(event.id);

        const message = event.data.message;
        if (message?.conversationId === conversationId) {
          if (event.type === "message.created") handlers.onMessageCreated(message);
          if (event.type === "message.deleted") handlers.onMessageDeleted?.(message);
        }

        const { messageId, reactions } = event.data;
        if (event.type === "message.reactions_changed" && event.data.conversationId === conversationId && messageId && reactions) {
          handlers.onReactionsChanged?.(messageId, reactions);
        }

        const conversation = event.data.conversation;
        if (event.type === "conversation.created" && conversation?.parentConversationId === conversationId) {
          handlers.onThreadCreated?.(conversation);
        }

        const thread = event.data.thread;
        if (thread?.parentConversationId === conversationId) {
          const reply = event.type === "message.created" || event.type === "message.deleted" ? event.type : null;
          handlers.onThreadUpdated?.(thread, reply && message ? { type: reply, message } : undefined);
        }
      };

      const routeConversationEvent = (envelope: WorkspaceDeliveryEnvelope) => {
        const event = envelope.data.event;
        if (!event || !conversationEventTypes.has(envelope.type)) return;
        for (const listener of [conversations.conversation, conversations.thread]) {
          if (!listener) continue;
          if (listener.cursor === null) listener.pending.push({ sequence: envelope.workspaceSequence, event });
          else if (envelope.workspaceSequence > listener.cursor) applyConversationEvent(listener, event);
        }
      };

      /**
       * Joins the conversation's channel into `slot`. `onAnswer` gets the first join's answer; the
       * snapshot of each join goes to `onSnapshot`, then the events that waited for it.
       */
      const openConversation = (
        slot: ConversationSlot,
        conversationId: string,
        handlers: ConversationHandlers,
        onAnswer: (result: Effect.Effect<unknown, RequestFailure>) => void,
        rejoined = false,
      ) => {
        conversations[slot]?.channel.leave();
        const channel = socket!.channel(`conversation:${conversationId}`);
        const listener: ConversationListener = { conversationId, handlers, channel, cursor: null, pending: [], seen: new Set() };
        conversations[slot] = listener;

        let answered = false;
        const answer = (result: Effect.Effect<unknown, RequestFailure>) => {
          if (answered) return;
          answered = true;
          onAnswer(result);
        };
        // Lost with the connection; the rejoin brings a new snapshot.
        channel.onError(() => {
          if (conversations[slot] === listener) listener.cursor = null;
        });
        channel
          .join()
          .receive("ok", (body: unknown) => {
            answer(Effect.succeed(body));
            const response = decodeNow(ConversationJoinResponse, `${slot} join`, body);
            if (!response || conversations[slot] !== listener) return;
            handlers.onSnapshot(response, rejoined);
            rejoined = true;
            listener.cursor = response.eventCursor;
            const pending = listener.pending;
            listener.pending = [];
            for (const { sequence, event } of pending) {
              if (sequence > response.eventCursor) applyConversationEvent(listener, event);
            }
          })
          .receive("error", (body: unknown) => answer(Effect.fail(replyError(body, `Failed to join ${slot}`))))
          .receive("timeout", () => answer(Effect.fail(new NotConnected({ message: `Joining ${slot} timed out` }))));
      };

      // Live events were lost: each open conversation starts again from a new snapshot.
      const reopenConversations = () => {
        for (const slot of ["conversation", "thread"] as const) {
          const listener = conversations[slot];
          if (listener) openConversation(slot, listener.conversationId, listener.handlers, () => undefined, true);
        }
      };

      const disconnect = Effect.gen(function* () {
        for (const pageId of yield* RcMap.keys(pages)) yield* RcMap.invalidate(pages, pageId);
        yield* leaveConversations;
        workspaceChannel?.leave();
        workspaceChannel = null;
        joined.closeUnsafe();
        socket?.disconnect();
        socket = null;
        socketToken = null;
        checkingConnection = false;
      });

      const connect = (token: string) =>
        Effect.gen(function* () {
          if (socket && socketToken === token) return;
          yield* disconnect;
          socket = new Socket(socketUrl(), { ...gzipOptions(), params: { token } });
          socketToken = token;
          socket.connect();
        });

      const checkConnection = (timeoutMs = 3_000) =>
        Effect.gen(function* () {
          const current = socket;
          if (!current) return;
          if (!current.isConnected()) {
            current.connect();
            return;
          }
          if (checkingConnection) return;

          checkingConnection = true;
          let answered = false;
          current.ping(() => {
            answered = true;
            checkingConnection = false;
          });
          yield* Effect.sleep(timeoutMs).pipe(
            Effect.andThen(
              Effect.sync(() => {
                checkingConnection = false;
                if (answered || socket !== current) return;
                // Handled like the socket's own unanswered heartbeat (Phoenix's `heartbeatTimeout`), sooner.
                const unanswered = current as unknown as { pendingHeartbeatRef: string | null; heartbeatTimeout(): void };
                unanswered.pendingHeartbeatRef ??= "connection-check";
                unanswered.heartbeatTimeout();
              }),
            ),
            Effect.forkDetach,
          );
        });

      const workspace = (token: string, workspaceId: string, handlers: WorkspaceHandlers) =>
        Effect.acquireRelease(
          Effect.gen(function* () {
            yield* connect(token);
            workspaceChannel?.leave();
            joined.closeUnsafe();

            const channel = socket!.channel(`workspace:${workspaceId}`, () => {
              const resume = loadWorkspaceResume(workspaceId);
              if (resume) return resume;
              // Without a snapshot's boundary yet (a page shown from this device first), from now:
              // the snapshot and the page catch-up bring what came before, not a replay of it all.
              const boundary = workspaceEventBoundaries.get(workspaceId);
              return boundary === undefined ? {} : { afterWorkspaceSequence: boundary };
            });
            workspaceChannel = channel;

            // A transition's results are of one moment: all are applied, in one go, before the
            // syncs it answers complete.
            channel.on("query:transition", (payload: { queries?: unknown; syncs?: unknown }) => {
              for (const entry of Array.isArray(payload.queries) ? payload.queries : []) {
                const { id, result, error } = (entry ?? {}) as { id?: unknown; result?: unknown; error?: unknown };
                if (typeof id !== "string") continue;
                const live = liveQueries.get(id);
                if (!live) continue;
                if (error !== undefined) {
                  // It stays subscribed: a later change may let it run.
                  live.handlers.onFailed(typeof error === "string" ? error : "Query failed");
                  continue;
                }
                // A pinned page keeps its range, or its open end, when it's subscribed again after a
                // reconnect.
                const page = (result as { page?: { endCursor?: unknown; openEnd?: unknown } } | undefined)?.page;
                if ("pin" in live.query && !("endCursor" in live.query) && !("openEnd" in live.query)) {
                  if (typeof page?.endCursor === "string") liveQueries.set(id, { ...live, query: { ...live.query, endCursor: page.endCursor } });
                  else if (page?.openEnd === true) liveQueries.set(id, { ...live, query: { ...live.query, openEnd: true } });
                }
                live.handlers.onResult(result);
              }
              for (const token of Array.isArray(payload.syncs) ? payload.syncs : []) {
                if (typeof token === "string") pendingSyncs.get(token)?.();
              }
            });

            channel.on("colors_changed", (payload: unknown) => {
              const palette = decodeNow(WorkspaceColors, "workspace colors", payload);
              if (palette) handlers.onColorsChanged(palette.colors);
            });

            channel.on("event", (payload: unknown) => {
              const event = decodeNow(WorkspaceDeliveryEnvelope, "workspace event", payload);
              if (!event) return;
              const resume = loadWorkspaceResume(workspaceId);
              if (resume?.sessionId === event.sessionId) {
                if (event.sequence <= resume.sequence) return;
                if (event.sequence !== resume.sequence + 1) {
                  saveWorkspaceResume(workspaceId, { sessionId: event.sessionId, sequence: event.sequence });
                  handlers.onResyncRequired();
                  reopenConversations();
                  return;
                }
              }
              saveWorkspaceResume(workspaceId, { sessionId: event.sessionId, sequence: event.sequence });
              handlers.onEvent(event);
              routeConversationEvent(event);
            });

            channel
              .join()
              .receive("ok", (payload: unknown) => {
                const response = decodeNow(WorkspaceJoinResponse, "workspace join", payload);
                if (!response) return handlers.onResyncRequired();
                saveWorkspaceResume(workspaceId, { sessionId: response.sessionId, sequence: response.sequence });
                if (response.resyncRequired) {
                  handlers.onResyncRequired();
                  reopenConversations();
                }
                joined.openUnsafe();
                // The server forgets queries and syncs with the channel: they're asked for again.
                // All at once, so their first results are of one transition: a row that moved
                // between pages meanwhile shows once.
                if (liveQueries.size > 0) channel.push("query:subscribe", { queries: [...liveQueries].map(([id, { query }]) => ({ ...query, id })) });
                for (const token of pendingSyncs.keys()) channel.push("query:sync", { token });
                handlers.onConnected(response);
              })
              .receive("error", () => handlers.onResyncRequired());
            channel.onError(() => {
              joined.closeUnsafe();
              handlers.onDisconnected();
            });
            return channel;
          }),
          (channel) =>
            Effect.sync(() => {
              if (workspaceChannel !== channel) return;
              channel.leave();
              workspaceChannel = null;
              joined.closeUnsafe();
            }),
        ).pipe(Effect.asVoid);

      const liveQueries = new Map<string, { query: object; handlers: LiveQueryHandlers }>();
      const pendingSyncs = new Map<string, () => void>();

      // Waits for an answer however long it takes, as Convex's mutations do: a token not yet
      // answered when the channel drops is asked for again once it's back (`query:sync` above).
      const syncLiveQueries = Effect.callback<void>((resume) => {
        if (liveQueries.size === 0) return resume(Effect.void);
        const token = crypto.randomUUID();
        pendingSyncs.set(token, () => {
          pendingSyncs.delete(token);
          resume(Effect.void);
        });
        if (workspaceChannel?.state === "joined") workspaceChannel.push("query:sync", { token });
        return Effect.sync(() => void pendingSyncs.delete(token));
      });

      const liveQuery = (id: string, query: object, handlers: LiveQueryHandlers) =>
        Effect.acquireRelease(
          Effect.sync(() => {
            liveQueries.set(id, { query, handlers });
            if (workspaceChannel?.state === "joined") workspaceChannel.push("query:subscribe", { queries: [{ ...query, id }] });
          }),
          () =>
            Effect.sync(() => {
              liveQueries.delete(id);
              if (workspaceChannel?.state === "joined") workspaceChannel.push("query:unsubscribe", { id });
            }),
        );

      const request = <S extends Schema.Decoder<unknown>>(
        event: string,
        payload: object,
        schema: S,
        { timeoutMs = 20_000, joinTimeoutMs = 5_000 }: { timeoutMs?: number; joinTimeoutMs?: number } = {},
      ) =>
        Effect.gen(function* () {
          if (workspaceChannel?.state !== "joined") {
            // Waiting for a socket that's down (between reconnect attempts) only delays the answer.
            if (socket && socket.connectionState() === "closed") {
              return yield* new NotConnected({ message: "Not available offline" });
            }
            yield* joined.await.pipe(
              Effect.timeoutOrElse({
                duration: joinTimeoutMs,
                orElse: () => Effect.fail(new NotConnected({ message: "Not available offline" })),
              }),
            );
          }
          const channel = workspaceChannel;
          if (!channel) return yield* new NotConnected({ message: "Not available offline" });

          const body = yield* Effect.callback<unknown, RequestFailure>((resume) => {
            channel
              .push(event, payload, timeoutMs)
              .receive("ok", (body: unknown) => resume(Effect.succeed(body)))
              .receive("error", (body: unknown) => resume(Effect.fail(replyError(body, "Request failed"))))
              .receive("timeout", () => resume(Effect.fail(new NotConnected({ message: "The server didn't answer" }))));
          });
          return yield* decode(schema, `answer to ${event}`)(body);
        }).pipe(
          Effect.tapError((err) =>
            Effect.sync(() => {
              if (!(err instanceof ServerError) || err.status !== 403 || err.code !== "forbidden") return;
              const workspaceId = app.getState().auth.workspaceId;
              if (workspaceId) app.getState().invalidateAuthorization(workspaceId);
            }),
          ),
        );

      const agentSession = (token: string, sessionId: string, handlers: AgentSessionHandlers) =>
        Effect.acquireRelease(
          Effect.gen(function* () {
            yield* connect(token);
            const channel = socket!.channel(`agent_session:${sessionId}`);
            channel.on("activity", (payload: unknown) => {
              const activity = decodeNow(AgentActivity, "agent activity", payload);
              if (activity) handlers.onActivity(activity);
            });
            channel.join().receive("ok", (payload: unknown) => {
              const live = decodeNow(AgentSessionLive, "agent session join", payload);
              if (live) handlers.onJoined(live);
            });
            return channel;
          }),
          (channel) => Effect.sync(() => channel.leave()),
        ).pipe(Effect.asVoid);

      const isOwnTransaction = (clientTransactionId: string | null | undefined) =>
        !!clientTransactionId && acceptedClientTransactionIds.has(clientTransactionId);

      const rememberAcceptedClientTransactionId = (clientTransactionId: string) =>
        Effect.gen(function* () {
          acceptedClientTransactionIds.add(clientTransactionId);
          yield* Effect.sleep("60 seconds").pipe(
            Effect.andThen(Effect.sync(() => acceptedClientTransactionIds.delete(clientTransactionId))),
            Effect.forkDetach,
          );
        });

      const pageEvents = (token: string, pageId: string, handlers: PageHandlers) =>
        Effect.gen(function* () {
          yield* connect(token);
          const { channel } = yield* RcMap.get(pages, pageId);
          yield* Effect.acquireRelease(
            Effect.sync(() => ({
              blocks: channel.on("blocks_changed", (payload: unknown) => {
                const event = decodeNow(BlocksChangedEvent, "page event", payload);
                if (!event || isOwnTransaction(event.clientTransactionId)) return;
                handlers.onBlocksChanged(event);
              }),
              table: channel.on("table_changed", (payload: unknown) => {
                const event = decodeNow(TableChangedEvent, "table event", payload);
                if (!event || isOwnTransaction(event.clientTransactionId)) return;
                handlers.onTableChanged?.(event);
                window.dispatchEvent(new CustomEvent("table_changed", { detail: event }));
              }),
              branches: channel.on("branches_changed", (event: { pageId: string }) => {
                window.dispatchEvent(new CustomEvent("branches_changed", { detail: event }));
              }),
            })),
            (refs) =>
              Effect.sync(() => {
                channel.off("blocks_changed", refs.blocks);
                channel.off("table_changed", refs.table);
                channel.off("branches_changed", refs.branches);
              }),
          );
        });

      const presence = (token: string, pageId: string, onPeers: (peers: PagePeer[]) => void) =>
        Effect.gen(function* () {
          yield* connect(token);
          const { channel, peers, onNewcomer } = yield* RcMap.get(pages, pageId);
          let cursor: PeerCursor | null = null;
          let alone = true;
          yield* SubscriptionRef.changes(peers).pipe(
            Stream.runForEach((list) =>
              Effect.sync(() => {
                alone = list.length === 0;
                onPeers(list);
              }),
            ),
            Effect.forkScoped,
          );
          // The latest cursor only: one waiting is replaced by the next.
          const cursors = yield* Queue.sliding<PeerCursor | null>(1);
          yield* Queue.take(cursors).pipe(
            Effect.tap((cursor) => Effect.sync(() => channel.push("cursor", cursor ?? { blockId: null }))),
            Effect.andThen(Effect.sleep(CURSOR_INTERVAL)),
            Effect.forever,
            Effect.forkScoped,
          );
          const share = () => {
            if (cursor) Queue.offerUnsafe(cursors, cursor);
          };
          yield* Effect.acquireRelease(
            Effect.sync(() => onNewcomer.add(share)),
            () => Effect.sync(() => onNewcomer.delete(share)),
          );
          return {
            sendCursor: (next: PeerCursor | null) => {
              cursor = next;
              if (!alone) Queue.offerUnsafe(cursors, next);
            },
          };
        });

      const joinConversation = (slot: ConversationSlot, token: string, conversationId: string, handlers: ConversationHandlers) =>
        Effect.gen(function* () {
          yield* connect(token);
          return yield* Effect.callback<unknown, RequestFailure>((resume) => {
            openConversation(slot, conversationId, handlers, resume);
          }).pipe(Effect.flatMap(decode(ConversationJoinResponse, `${slot} join`)));
        });

      const pushConversation = <S extends Schema.Decoder<unknown>>(
        slot: ConversationSlot,
        event: string,
        payload: object,
        schema: S,
        failure: string,
      ) =>
        Effect.gen(function* () {
          const channel = conversations[slot]?.channel;
          if (!channel) return yield* new NotConnected({ message: slot === "thread" ? "Thread is not connected" : "Conversation is not connected" });
          const body = yield* Effect.callback<unknown, RequestFailure>((resume) => {
            channel
              .push(event, payload)
              .receive("ok", (body: unknown) => resume(Effect.succeed(body)))
              .receive("error", (body: unknown) => resume(Effect.fail(replyError(body, failure))))
              .receive("timeout", () => resume(Effect.fail(new NotConnected({ message: `${failure}: the server didn't answer` }))));
          });
          return yield* decode(schema, `answer to ${event}`)(body);
        });

      yield* Effect.addFinalizer(() => disconnect);

      return Realtime.of({
        connect,
        disconnect,
        checkConnection,
        workspace,
        workspaceStarted: Effect.sync(() => workspaceChannel !== null),
        sendClientActivity: (payload) =>
          Effect.sync(() => {
            if (workspaceChannel?.state === "joined") {
              workspaceChannel.push("client:activity", payload);
            }
          }),
        setWorkspaceEventBoundary: (workspaceId, sequence) =>
          Effect.sync(() => {
            if (Number.isInteger(sequence) && sequence >= 0) workspaceEventBoundaries.set(workspaceId, sequence);
          }),
        keepPages: (pageIds) => Effect.sync(() => void workspaceChannel?.push("pages:keep", { pageIds })),
        request,
        liveQuery,
        syncLiveQueries,
        isOwnTransaction,
        rememberAcceptedClientTransactionId,
        pageEvents,
        presence,
        joinConversation,
        pushConversation,
        leaveConversations,
        agentSession,
      });
    }),
  );
}

/** A channel's error reply: `httpStatus` is the HTTP status it stands for, `reason` or `error` what went wrong. */
function replyError(body: unknown, fallback: string): ServerError {
  const reply = (typeof body === "object" && body !== null ? body : {}) as {
    httpStatus?: unknown;
    error?: unknown;
    reason?: unknown;
    code?: unknown;
    requestId?: unknown;
  };
  const message = typeof reply.error === "string" ? reply.error : typeof reply.reason === "string" ? reply.reason : fallback;
  return new ServerError({
    status: typeof reply.httpStatus === "number" ? reply.httpStatus : 500,
    message: withRequestId(message, reply.requestId),
    code: typeof reply.code === "string" ? reply.code : undefined,
    body: reply,
  });
}

function workspaceResumeKey(workspaceId: string): string {
  return `workspace-delivery:${workspaceId}`;
}

const WorkspaceResume = Schema.fromJsonString(
  Schema.Struct({ sessionId: Schema.String, sequence: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)) }),
);

function loadWorkspaceResume(workspaceId: string): WorkspaceResumeState | null {
  const raw = sessionStorage.getItem(workspaceResumeKey(workspaceId));
  if (!raw) return null;
  const decoded = Schema.decodeUnknownOption(WorkspaceResume)(raw);
  return decoded._tag === "Some" ? decoded.value : null;
}

function saveWorkspaceResume(workspaceId: string, state: WorkspaceResumeState): void {
  const current = loadWorkspaceResume(workspaceId);
  if (current?.sessionId === state.sessionId && current.sequence > state.sequence) return;
  sessionStorage.setItem(workspaceResumeKey(workspaceId), JSON.stringify(state));
}
