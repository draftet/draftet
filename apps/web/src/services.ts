import { Effect, Schema, Stream } from "effect";
import { Access } from "./client/Access";
import { Agents } from "./client/Agents";
import { AppCalls } from "./client/AppCalls";
import { Auth } from "./client/Auth";
import { AuthConnections } from "./client/AuthConnections";
import { Emojis, Files, People } from "./client/Files";
import { Branches, History } from "./client/History";
import { Pages } from "./client/Pages";
import { PageSync } from "./client/PageSync";
import { Permissions } from "./client/Permissions";
import { Realtime, type AgentSessionHandlers, type ClientActivityPayload, type ConversationHandlers, type ConversationSlot, type PageHandlers, type WorkspaceHandlers } from "./client/Realtime";
import { Notifications, type ListNotificationsOptions, type NotificationTab, type PushSubscriptionInput, type UpdateNotificationPreferencesInput } from "./client/Notifications";
import { Search, type SearchQueryOptions } from "./client/Search";
import { promised, run, runScoped, runtime } from "./client/runtime";
import {
  ConversationMessage,
  ConversationMessagePage,
  ConversationSummary,
  MessageReaction,
  type HistoryLimits,
  type MessageAttachment,
  type MessageBodyFormat,
  type MessageMention,
  type PageChanges,
  type PagePeer,
  type PeerCursor,
  type TableGroupsRequest,
  type TableGroupsResponse,
  type TableRowsResponse,
  type TableSyncResponse,
} from "./client/schema";
import { Sidebar } from "./client/Sidebar";
import { Sync, type LocalChange } from "./client/Sync";
import { Tables, type LiveTableQuery } from "./client/Tables";
import { TableSync } from "./client/TableSync";
import { Tasks } from "./client/Tasks";
import { Trash } from "./client/Trash";
import { Colors } from "./client/Colors";
import { Themes } from "./client/Themes";
import { Unsent } from "./client/Unsent";
import { Usage } from "./client/Usage";

/**
 * The client's services (`client/`) for the UI: each call runs its effect on the client's runtime
 * and resolves with the result, or rejects with its error.
 */

export * from "./client/schema";
export type { AppDashboard, AppDeployment, AppDescription, AppKey, AppNetworkMode, AppOAuthClient, AppOAuthGrant, AppRunResult, AppSchema, AppSettings, AppShareableTable, AppSharedTable, CliDeviceCodeInfo, CliToken, LiveTableQuery } from "./client/Tables";
export type { BlockTextCommand, ChildType, CreateBlockResult, SpaceTarget } from "./client/Pages";
export type { FollowUpMode, OAuthAuthorization } from "./client/Agents";
export type { AgentSessionHandlers, ThreadChange } from "./client/Realtime";
export type { PersonalSpaceLimitsInput } from "./client/Usage";
export type { TrashListOptions } from "./client/Trash";
export type { ListNotificationsOptions, NotificationTab, PushSubscriptionInput, UpdateNotificationPreferencesInput } from "./client/Notifications";
export type { ClientActivityPayload } from "./client/Realtime";
export { errorMessage } from "./client/errors";

export const authService = promised(Auth);
export const syncService = promised(Sync);
export const pageService = promised(Pages);
export const pageSyncService = promised(PageSync);
export const tableSyncService = promised(TableSync);
export const tableService = promised(Tables);

/** Keeps a view's rows of a table the device doesn't keep live (`Tables.liveRows`); returns how to stop. */
export function liveTableRows(
  table: TableSyncResponse,
  onRows: (rows: TableRowsResponse) => void,
  onFailed: (reason: string) => void,
): () => void {
  return runScoped(Tables.use((tables) => tables.liveRows(table, onRows, onFailed)));
}
/** Keeps a query of a table's rows live (`Tables.liveQuery`); returns how to stop. */
export function liveTableQuery(
  query: LiveTableQuery,
  onRows: (rows: TableRowsResponse) => void,
  onFailed: (reason: string) => void,
): () => void {
  return runScoped(Tables.use((tables) => tables.liveQuery(query, onRows, onFailed)));
}
/** Keeps a grouped table query live (`Tables.liveGroups`); returns how to stop. */
export function liveTableGroups(
  tableId: string,
  request: TableGroupsRequest,
  onGroups: (groups: TableGroupsResponse) => void,
  onFailed: (reason: string) => void,
): () => void {
  return runScoped(Tables.use((tables) => tables.liveGroups(tableId, request, onGroups, onFailed)));
}
/** Keeps a query of an app's functions live (`Tables.liveFunction`); returns how to stop. */
export function liveFunction(
  appId: string,
  name: string,
  args: unknown,
  onResult: (result: unknown) => void,
  onFailed: (reason: string) => void,
  embedBlockId?: string,
): () => void {
  return runScoped(Tables.use((tables) => tables.liveFunction(appId, name, args, onResult, onFailed, embedBlockId)));
}
export const taskService = promised(Tasks);
export const sidebarService = promised(Sidebar);
export const permissionService = promised(Permissions);
export const authConnectionService = promised(AuthConnections);
export const historyService = promised(History);
export const branchService = promised(Branches);
export const fileService = promised(Files);
export const agentService = promised(Agents);
export const themeService = promised(Themes);
export const colorService = promised(Colors);
export const emojiService = promised(Emojis);
export const usageService = promised(Usage);
export const trashService = promised(Trash);
export const notificationService = promised(Notifications);
export const appCallService = promised(AppCalls);
export const unsentService = promised(Unsent);

export function sendClientActivity(payload: ClientActivityPayload): void {
  void run(Realtime.use((realtime) => realtime.sendClientActivity(payload))).catch(() => undefined);
}

/** Follows an agent session's live activity; returns how to stop. */
export function followAgentSession(token: string, sessionId: string, handlers: AgentSessionHandlers): () => void {
  return runScoped(Realtime.use((realtime) => realtime.agentSession(token, sessionId, handlers)));
}

export const historySettingsService = {
  get: (workspaceId: string) => run(History.use((history) => history.settings(workspaceId))),
  /** `null` resets a value to the default. */
  update: (workspaceId: string, values: { [key in keyof HistoryLimits]?: number | null }) =>
    run(History.use((history) => history.updateSettings(workspaceId, values))),
};

export const peopleService = {
  search: (workspaceId: string, resourceId: string, query: string, signal?: AbortSignal) =>
    run(People.use((people) => people.search(workspaceId, resourceId, query)), signal),
  searchShareTargets: (workspaceId: string, resourceId: string, query: string, signal?: AbortSignal) =>
    run(People.use((people) => people.searchShareTargets(workspaceId, resourceId, query)), signal),
};

export const searchService = {
  search: (workspaceId: string, query: string, opts?: SearchQueryOptions, signal?: AbortSignal) =>
    run(Search.use((search) => search.search(workspaceId, query, opts)), signal),
};

export const refreshAuthorization = (workspaceId: string) => run(Access.use((access) => access.refresh(workspaceId)));

/** Calls `listener` with the blocks each local edit changed; returns how to stop. */
export function onLocalChanges(listener: (workspaceId: string, blockIds: string[]) => void): () => void {
  return runScoped(
    Sync.use((sync) =>
      Stream.runForEach(sync.localChanges, ({ workspaceId, blockIds }: LocalChange) => Effect.sync(() => listener(workspaceId, blockIds))),
    ),
  );
}

// Page sync (`client/PageSync.ts`)

/** Keeps the workspace current; `onChanged` gets the pages that changed. Returns how to stop. */
export function startPageSync(workspaceId: string, onChanged: (pageIds: string[]) => void): () => void {
  return runScoped(PageSync.use((pageSync) => pageSync.run(workspaceId, onChanged)));
}

export const resumePageSync = () => void run(PageSync.use((pageSync) => pageSync.resume));
export const pagesChanged = (changes: PageChanges) => void run(PageSync.use((pageSync) => pageSync.pagesChanged(changes)));
export const tablesChanged = (tableIds: string[]) => void run(PageSync.use((pageSync) => pageSync.tablesChanged(tableIds)));

// Realtime (`client/Realtime.ts`)

export const checkConnection = () => void run(Realtime.use((realtime) => realtime.checkConnection()));
export const disconnectRealtime = () => void run(Realtime.use((realtime) => realtime.disconnect));

/** Whether this device submitted the transaction, so its change is already applied locally. */
export const isOwnTransaction = (clientTransactionId: string | null | undefined) =>
  runtime.runSync(Realtime.use((realtime) => Effect.succeed(realtime.isOwnTransaction(clientTransactionId))));

/** Joins the workspace channel; returns how to leave it. */
export function joinWorkspaceChannel(token: string, workspaceId: string, handlers: WorkspaceHandlers): () => void {
  return runScoped(Realtime.use((realtime) => realtime.workspace(token, workspaceId, handlers)));
}

/** Listens to a page's block and table changes; returns how to stop. */
export function subscribePageChannel(token: string, pageId: string, handlers: PageHandlers): () => void {
  return runScoped(Realtime.use((realtime) => realtime.pageEvents(token, pageId, handlers)));
}

/**
 * Joins the page's presence: `onPeers` gets the other tabs on the page whenever they or their
 * cursors change. `sendCursor` shares this tab's cursor while there are others, at most every 80 ms.
 */
export function joinPagePresence(
  token: string,
  pageId: string,
  onPeers: (peers: PagePeer[]) => void,
): { sendCursor(cursor: PeerCursor | null): void; leave(): void } {
  let send: ((cursor: PeerCursor | null) => void) | null = null;
  let waiting: PeerCursor | null | undefined;
  const leave = runScoped(
    Realtime.use((realtime) => realtime.presence(token, pageId, onPeers)).pipe(
      Effect.tap((joined) =>
        Effect.sync(() => {
          send = joined.sendCursor;
          if (waiting !== undefined) send(waiting);
        }),
      ),
    ),
  );
  return {
    sendCursor(cursor) {
      if (send) send(cursor);
      else waiting = cursor;
    },
    leave,
  };
}

const conversation = <S extends Schema.Decoder<unknown>>(slot: ConversationSlot, event: string, payload: object, schema: S, failure: string) =>
  run(Realtime.use((realtime) => realtime.pushConversation(slot, event, payload, schema, failure)));

const Message = Schema.Struct({ message: ConversationMessage });
const MessagePage = Schema.Struct({ messagePage: ConversationMessagePage });

export const joinConversationChannel = (token: string, conversationId: string, handlers: ConversationHandlers) =>
  run(Realtime.use((realtime) => realtime.joinConversation("conversation", token, conversationId, handlers)));
export const joinThreadChannel = (token: string, threadId: string, handlers: ConversationHandlers) =>
  run(Realtime.use((realtime) => realtime.joinConversation("thread", token, threadId, handlers)));
export const disconnectConversationRealtime = () => void run(Realtime.use((realtime) => realtime.leaveConversations));

export type SendMessageOptions = {
  bodyFormat?: MessageBodyFormat;
  attachments?: MessageAttachment[];
};

export const sendConversationMessage = (body: string, mentions: MessageMention[] = [], options: SendMessageOptions = {}) =>
  conversation(
    "conversation",
    "message:create",
    {
      body,
      mentions,
      ...(options.bodyFormat ? { bodyFormat: options.bodyFormat } : {}),
      ...(options.attachments && options.attachments.length > 0 ? { attachments: options.attachments } : {}),
    },
    Message,
    "Failed to send message",
  ).then((answer) => answer.message);
export const createMessageThread = (messageId: string) =>
  conversation("conversation", "thread:create", { messageId }, Schema.Struct({ conversation: ConversationSummary }), "Failed to create thread").then(
    (answer) => answer.conversation,
  );
export const deleteConversationMessage = (messageId: string) =>
  conversation("conversation", "message:delete", { messageId }, Message, "Failed to delete message").then((answer) => answer.message);
export const markConversationRead = (messageId: string) =>
  conversation("conversation", "read:mark", { messageId }, Schema.Unknown, "Failed to mark read").then(() => undefined);
export const loadConversationMessagesAround = (messageId: string) =>
  conversation("conversation", "messages:around", { messageId }, MessagePage, "Failed to load messages").then((answer) => answer.messagePage);
export const loadConversationMessagesBefore = (messageId: string) =>
  conversation("conversation", "messages:before", { messageId }, MessagePage, "Failed to load older messages").then((answer) => answer.messagePage);
export const loadConversationMessagesAfter = (messageId: string) =>
  conversation("conversation", "messages:after", { messageId }, MessagePage, "Failed to load newer messages").then((answer) => answer.messagePage);
export const loadLatestConversationMessages = () =>
  conversation("conversation", "messages:latest", {}, MessagePage, "Failed to load latest messages").then((answer) => answer.messagePage);

/** A reaction as the server takes it: a Unicode emoji or a custom emoji's id. */
export type ReactionEmoji = { emoji: string } | { customEmojiId: string };

const Reactions = Schema.Struct({ reactions: Schema.Array(MessageReaction) });

/** Adds or takes off this user's reaction; the message's reactions after it. */
export const changeMessageReaction = (slot: ConversationSlot, messageId: string, reaction: ReactionEmoji, add: boolean) =>
  conversation(slot, add ? "reaction:add" : "reaction:remove", { messageId, ...reaction }, Reactions, "Failed to change reaction").then(
    (answer) => answer.reactions,
  );

export const sendThreadMessage = (body: string, mentions: MessageMention[] = [], options: SendMessageOptions = {}) =>
  conversation(
    "thread",
    "message:create",
    {
      body,
      mentions,
      ...(options.bodyFormat ? { bodyFormat: options.bodyFormat } : {}),
      ...(options.attachments && options.attachments.length > 0 ? { attachments: options.attachments } : {}),
    },
    Message,
    "Failed to send reply",
  ).then((answer) => answer.message);
export const deleteThreadMessage = (messageId: string) =>
  conversation("thread", "message:delete", { messageId }, Message, "Failed to delete reply").then((answer) => answer.message);
export const markThreadRead = (messageId: string) =>
  conversation("thread", "read:mark", { messageId }, Schema.Unknown, "Failed to mark thread read").then(() => undefined);
export const loadThreadMessagesAround = (messageId: string) =>
  conversation("thread", "messages:around", { messageId }, MessagePage, "Failed to load replies").then((answer) => answer.messagePage);
export const loadThreadMessagesBefore = (messageId: string) =>
  conversation("thread", "messages:before", { messageId }, MessagePage, "Failed to load older replies").then((answer) => answer.messagePage);
