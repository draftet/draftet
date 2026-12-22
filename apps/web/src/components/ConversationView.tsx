import React from "react";
import type { LocalSnapshot } from "db-js";
import {
  buildMessageLink,
  formatDayLabel,
  formatFullDateTime,
  isCompactFollowUp,
  localDayKey,
} from "../conversationHelpers.mjs";
import { appIcons } from "../icons";
import {
  changeMessageReaction,
  createMessageThread,
  deleteConversationMessage,
  deleteThreadMessage,
  disconnectConversationRealtime,
  joinConversationChannel,
  joinThreadChannel,
  loadConversationMessagesAfter,
  loadConversationMessagesAround,
  loadConversationMessagesBefore,
  loadLatestConversationMessages,
  loadThreadMessagesAround,
  loadThreadMessagesBefore,
  markConversationRead,
  markThreadRead,
  sendConversationMessage,
  sendThreadMessage,
  type ConversationJoinResponse,
  type ConversationMessage,
  type ConversationSummary,
  type MessageBodyFormat,
  type MessageMention,
  type MessageReaction,
  type ReactionEmoji,
  type ThreadChange,
  type ThreadSummary,
} from "../services";
import { AppIcon } from "./AppIcon";
import { MentionInput, prepareMentionMessage } from "./MentionInput";
import {
  AppAttachmentPicker,
  AuthorAvatar,
  AuthorLabel,
  MessageAttachments,
  MessageBody,
  type PendingAttachment,
} from "./MessageContent";
import { ReactionActions, ReactionBar, type ToggleReaction } from "./MessageReactions";
import { Menu, MenuItem, TriggerButton } from "./overlays";

const MAX_ATTACHMENTS = 4;

type ConversationViewProps = {
  canDeleteAnyMessage: boolean;
  canDeleteOwnMessage: boolean;
  canPost: boolean;
  data: LocalSnapshot;
  token: string;
  initialMessageId?: string | null;
  initialReplyId?: string | null;
  onClearInitialMessage?: () => void;
  onNavigateHref?: (href: string) => void;
};

export function ConversationView({
  canDeleteAnyMessage,
  canDeleteOwnMessage,
  canPost,
  data,
  token,
  initialMessageId = null,
  initialReplyId = null,
  onClearInitialMessage,
  onNavigateHref,
}: ConversationViewProps) {
  const [messages, setMessages] = React.useState<ConversationMessage[]>([]);
  const [draft, setDraft] = React.useState("");
  const [draftMentions, setDraftMentions] = React.useState<MessageMention[]>([]);
  const [bodyFormat, setBodyFormat] = React.useState<MessageBodyFormat>("markdown");
  const [pendingAttachments, setPendingAttachments] = React.useState<PendingAttachment[]>([]);
  const [attachOpen, setAttachOpen] = React.useState(false);
  const [activeThread, setActiveThread] = React.useState<{
    conversation: ConversationSummary;
    parentMessage: ConversationMessage;
    targetReplyId?: string | null;
  } | null>(null);
  const [firstUnreadMessageId, setFirstUnreadMessageId] = React.useState<string | null>(null);
  const [unreadCount, setUnreadCount] = React.useState(0);
  const [hasOlderMessages, setHasOlderMessages] = React.useState(false);
  const [hasNewerMessages, setHasNewerMessages] = React.useState(false);
  const [loadingOlderMessages, setLoadingOlderMessages] = React.useState(false);
  const [loadingNewerMessages, setLoadingNewerMessages] = React.useState(false);
  const [highlightedMessageId, setHighlightedMessageId] = React.useState<string | null>(null);
  const [copiedMessageId, setCopiedMessageId] = React.useState<string | null>(null);
  const [status, setStatus] = React.useState<"connecting" | "ready" | "error">("connecting");
  const [error, setError] = React.useState<string | null>(null);

  const messageRefs = React.useRef(new Map<string, HTMLElement>());
  const pendingJumpMessageId = React.useRef<{ id: string; highlight: boolean } | null>(null);
  const pendingScrollBottom = React.useRef(false);
  /** A message to keep at this distance from the top of the list when the list is replaced. */
  const pendingAnchor = React.useRef<{ messageId: string; top: number } | null>(null);
  const preservedScroll = React.useRef<{ height: number; top: number } | null>(null);
  const messagesContainerRef = React.useRef<HTMLDivElement | null>(null);
  const messagesEndRef = React.useRef<HTMLDivElement | null>(null);
  /** The list stops short of the newest message, so appending live ones would leave a gap. */
  const hasNewerRef = React.useRef(false);
  hasNewerRef.current = hasNewerMessages;
  /** Read marks of this view, whose events must not clear the unread state it opened with. */
  const ownReadMarks = React.useRef(new Set<string>());
  const openThreadId = React.useRef<string | null>(null);
  openThreadId.current = activeThread?.conversation.id ?? null;
  const initialMessageIdRef = React.useRef<string | null>(initialMessageId);
  initialMessageIdRef.current = initialMessageId;
  const initialReplyIdRef = React.useRef<string | null>(initialReplyId);
  initialReplyIdRef.current = initialReplyId;
  const consumedInitialTargetRef = React.useRef<string | null>(null);

  React.useEffect(() => {
    let active = true;
    ownReadMarks.current = new Set();
    consumedInitialTargetRef.current = null;
    pendingJumpMessageId.current = null;
    pendingScrollBottom.current = false;
    pendingAnchor.current = null;
    preservedScroll.current = null;

    setStatus("connecting");
    setError(null);
    setMessages([]);
    setActiveThread(null);
    setFirstUnreadMessageId(null);
    setUnreadCount(0);
    setDraft("");
    setDraftMentions([]);
    setPendingAttachments([]);
    setAttachOpen(false);
    setHighlightedMessageId(null);
    setCopiedMessageId(null);
    setHasOlderMessages(false);
    setHasNewerMessages(false);

    joinConversationChannel(token, data.root.id, {
      onMessageCreated: (message) => {
        if (hasNewerRef.current) return;
        if (isNearMessageListBottom()) pendingScrollBottom.current = true;
        setMessages((current) => appendMessage(current, message));
      },
      onMessageDeleted: (message) => {
        setMessages((current) => applyMessageDeleted(current, message));
      },
      onReactionsChanged: (messageId, reactions) => {
        setMessages((current) => applyReactions(current, messageId, reactions));
      },
      onThreadCreated: (conversation) => {
        setMessages((current) =>
          applyThreadSummary(current, {
            threadId: conversation.id,
            parentMessageId: conversation.parentMessageId ?? conversation.parentId,
            parentConversationId: data.root.id,
            replyCount: 0,
          }),
        );
      },
      onThreadUpdated: (thread, change) => {
        const opened = openThreadId.current === thread.threadId;
        setMessages((current) =>
          applyThreadSummary(
            change && !opened ? countThreadChange(current, thread, change, data.actor.id) : current,
            thread,
          ),
        );
      },
      onSnapshot: (response, rejoined) => {
        if (!active) return;
        setStatus("ready");
        if (rejoined && (hasNewerRef.current || !isNearMessageListBottom())) {
          void reloadAroundReadingPosition(() => active);
          return;
        }
        if (rejoined) {
          pendingScrollBottom.current = true;
          showMessagePage(response.messagePage);
          return;
        }

        const unreadId = response.readState.firstUnreadMessageId ?? null;
        const unreadTotal = response.readState.unreadCount;
        setFirstUnreadMessageId(unreadId);
        setUnreadCount(unreadTotal);

        const targetId = initialMessageIdRef.current;
        const targetReply = initialReplyIdRef.current;
        if (targetId) {
          consumedInitialTargetRef.current = `${targetId}:${targetReply ?? ""}`;
          onClearInitialMessage?.();
          const existingParent = response.messagePage.messages.find((item) => item.id === targetId);
          if (existingParent) {
            pendingJumpMessageId.current = { id: targetId, highlight: !targetReply };
            showMessagePage(response.messagePage);
            if (targetReply) void openThreadForReply(existingParent, targetReply);
          } else {
            showMessagePage(response.messagePage);
            void loadConversationMessagesAround(targetId)
              .then((page) => {
                if (!active) return;
                pendingJumpMessageId.current = { id: targetId, highlight: !targetReply };
                showMessagePage(page);
                if (targetReply) {
                  const parent = page.messages.find((item) => item.id === targetId);
                  if (parent) void openThreadForReply(parent, targetReply);
                }
              })
              .catch(() => {
                if (!active) return;
                pendingScrollBottom.current = true;
              });
          }
          return;
        }

        if (unreadId && unreadTotal > 0) {
          if (response.messagePage.messages.some((item) => item.id === unreadId)) {
            pendingJumpMessageId.current = { id: unreadId, highlight: false };
            showMessagePage(response.messagePage);
          } else {
            void loadConversationMessagesAround(unreadId)
              .then((page) => {
                if (!active) return;
                pendingJumpMessageId.current = { id: unreadId, highlight: false };
                showMessagePage(page);
              })
              .catch(() => {
                if (!active) return;
                pendingScrollBottom.current = true;
                showMessagePage(response.messagePage);
              });
          }
          return;
        }

        pendingScrollBottom.current = true;
        showMessagePage(response.messagePage);
      },
    }).catch((err) => {
      if (!active) return;
      setError(err instanceof Error ? err.message : "Failed to load conversation");
      setStatus("error");
    });

    return () => {
      active = false;
      disconnectConversationRealtime();
    };
  }, [data.root.id, token]);

  // Handle in-channel message and thread-reply deep links after the channel is already open.
  React.useEffect(() => {
    if (status !== "ready" || !initialMessageId) return;
    const key = `${initialMessageId}:${initialReplyId ?? ""}`;
    if (consumedInitialTargetRef.current === key) return;
    consumedInitialTargetRef.current = key;
    const replyTarget = initialReplyId;
    onClearInitialMessage?.();
    void jumpToMessage(initialMessageId, { clearUnread: false, highlight: !replyTarget, openReplyId: replyTarget });
  }, [initialMessageId, initialReplyId, status]);

  React.useLayoutEffect(() => {
    const container = messagesContainerRef.current;
    const scrollSnapshot = preservedScroll.current;
    if (container && scrollSnapshot) {
      container.scrollTop = container.scrollHeight - scrollSnapshot.height + scrollSnapshot.top;
      preservedScroll.current = null;
    }

    const anchor = pendingAnchor.current;
    const anchorElement = anchor && messageRefs.current.get(anchor.messageId);
    if (container && anchor && anchorElement) {
      container.scrollTop += anchorElement.getBoundingClientRect().top - container.getBoundingClientRect().top - anchor.top;
    }
    pendingAnchor.current = null;

    const jump = pendingJumpMessageId.current;
    if (jump && scrollAndHighlightMessage(jump.id, jump.highlight)) {
      pendingJumpMessageId.current = null;
    }

    if (pendingScrollBottom.current) {
      messagesEndRef.current?.scrollIntoView({ block: "end" });
      pendingScrollBottom.current = false;
    }
  }, [messages]);

  React.useEffect(() => {
    markLatestMessageReadIfSeen();
    document.addEventListener("visibilitychange", markLatestMessageReadIfSeen);
    return () => document.removeEventListener("visibilitychange", markLatestMessageReadIfSeen);
  }, [messages, status, hasNewerMessages]);

  React.useEffect(() => {
    function handleWorkspaceMessageEvent(event: Event) {
      const workspaceEvent = (event as CustomEvent<{ type?: string; data?: Record<string, unknown> }>).detail;
      if (workspaceEvent?.type !== "conversation.read") return;
      if (workspaceEvent.data?.userId !== data.actor.id) return;
      const readConversationId = workspaceEvent.data?.conversationId as string;
      setMessages((current) => applyThreadRead(current, readConversationId, workspaceEvent.data?.lastReadAt as string));
      if (readConversationId !== data.root.id) return;
      if (ownReadMarks.current.has(workspaceEvent.data?.lastReadMessageId as string)) return;

      setFirstUnreadMessageId(null);
      setUnreadCount(0);
    }

    window.addEventListener("workspace_message_event", handleWorkspaceMessageEvent);
    return () => window.removeEventListener("workspace_message_event", handleWorkspaceMessageEvent);
  }, [data.actor.id, data.root.id]);

  async function sendMessage() {
    const originalDraft = draft;
    const originalMentions = draftMentions;
    const originalAttachments = pendingAttachments;
    const prepared = prepareMentionMessage(draft, draftMentions);
    const hasAttachments = pendingAttachments.length > 0;
    const body = prepared.body || (hasAttachments ? `Shared ${pendingAttachments.map((item) => item.label).join(", ")}` : "");
    if (!body || status !== "ready" || !canPost) return;

    setDraft("");
    setDraftMentions([]);
    setPendingAttachments([]);
    setAttachOpen(false);
    setError(null);

    let message: ConversationMessage;
    try {
      pendingScrollBottom.current = true;
      message = await sendConversationMessage(body, prepared.body ? prepared.mentions : [], {
        bodyFormat,
        attachments: pendingAttachments.map((item) => item.attachment),
      });
    } catch (err) {
      setDraft(originalDraft);
      setDraftMentions(originalMentions);
      setPendingAttachments(originalAttachments);
      setError(err instanceof Error ? err.message : "Failed to send message");
      return;
    }

    if (!hasNewerRef.current) {
      setMessages((current) => appendMessage(current, message));
      return;
    }
    try {
      showMessagePage(await loadConversationMessagesAround(message.id));
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to load message");
    }
  }

  /** Replaces the list: a page from elsewhere in the history wouldn't connect to what's loaded. */
  function showMessagePage(page: { messages: readonly ConversationMessage[]; hasOlder: boolean; hasNewer: boolean }) {
    setMessages([...page.messages]);
    setHasOlderMessages(page.hasOlder);
    setHasNewerMessages(page.hasNewer);
  }

  /**
   * After a lost connection while reading further up: what came or went meanwhile can be anywhere
   * in the list, so it's loaded anew around the messages in view, which stay where they are.
   */
  async function reloadAroundReadingPosition(isActive: () => boolean) {
    const container = messagesContainerRef.current;
    if (!container) return;
    const containerTop = container.getBoundingClientRect().top;
    const inView = Array.from(container.querySelectorAll<HTMLElement>("[data-message-id]"))
      .filter((element) => element.getBoundingClientRect().bottom > containerTop)
      .slice(0, 5);

    for (const element of inView) {
      const messageId = element.dataset.messageId!;
      try {
        // Fails for a message deleted meanwhile; the next one in view does as well.
        const page = await loadConversationMessagesAround(messageId);
        if (!isActive()) return;
        pendingAnchor.current = { messageId, top: element.getBoundingClientRect().top - containerTop };
        showMessagePage(page);
        return;
      } catch {
        continue;
      }
    }
    if (isActive()) setHasNewerMessages(true);
  }

  async function openThreadForReply(parentMessage: ConversationMessage, replyId: string) {
    try {
      const conversation = await createMessageThread(parentMessage.id);
      setActiveThread({ conversation, parentMessage, targetReplyId: replyId });
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to open thread");
    }
  }

  async function answerMessage(message: ConversationMessage) {
    try {
      const conversation = await createMessageThread(message.id);
      setActiveThread({ conversation, parentMessage: message, targetReplyId: null });
      setMessages((current) =>
        applyThreadSummary(current, {
          threadId: conversation.id,
          parentMessageId: message.id,
          parentConversationId: data.root.id,
          replyCount: message.threadReplyCount ?? 0,
        }),
      );
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to create thread");
    }
  }

  function toggleReaction(message: ConversationMessage, reaction: ReactionEmoji, add: boolean) {
    changeMessageReaction("conversation", message.id, reaction, add).then(
      (reactions) => setMessages((current) => applyReactions(current, message.id, reactions)),
      (err) => setError(err instanceof Error ? err.message : "Failed to change reaction"),
    );
  }

  async function deleteMessage(message: ConversationMessage) {
    try {
      const deleted = await deleteConversationMessage(message.id);
      setMessages((current) => applyMessageDeleted(current, deleted));
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to delete message");
    }
  }

  async function copyMessageLink(message: ConversationMessage) {
    const url = buildMessageLink(window.location.origin, data.root.id, message.id);
    try {
      await navigator.clipboard.writeText(url);
      setCopiedMessageId(message.id);
      window.setTimeout(() => {
        setCopiedMessageId((current) => (current === message.id ? null : current));
      }, 1_800);
    } catch {
      window.prompt("Copy link to message:", url);
    }
  }

  async function jumpToMessage(
    messageId: string,
    options: { clearUnread?: boolean; highlight?: boolean; openReplyId?: string | null } = {},
  ) {
    const { clearUnread = true, highlight = true, openReplyId = null } = options;
    try {
      let parentMessage = messages.find((item) => item.id === messageId) ?? null;
      if (!scrollAndHighlightMessage(messageId, highlight)) {
        const page = await loadConversationMessagesAround(messageId);
        pendingJumpMessageId.current = { id: messageId, highlight };
        showMessagePage(page);
        parentMessage = page.messages.find((item) => item.id === messageId) ?? parentMessage;
      }
      if (openReplyId && parentMessage) {
        void openThreadForReply(parentMessage, openReplyId);
      }
      if (clearUnread) {
        setFirstUnreadMessageId(null);
        setUnreadCount(0);
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to load message");
    }
  }

  async function jumpToLatest() {
    if (status !== "ready") return;
    try {
      const page = await loadLatestConversationMessages();
      pendingScrollBottom.current = true;
      showMessagePage(page);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to load latest messages");
    }
  }

  async function loadOlderMessages() {
    if (loadingOlderMessages || !hasOlderMessages || messages.length === 0 || status !== "ready") return;
    const firstMessage = messages[0];
    const container = messagesContainerRef.current;
    if (container) {
      preservedScroll.current = { height: container.scrollHeight, top: container.scrollTop };
    }

    setLoadingOlderMessages(true);
    try {
      const page = await loadConversationMessagesBefore(firstMessage.id);
      setMessages((current) => mergeMessageWindow(current, page.messages));
      setHasOlderMessages(page.hasOlder);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to load older messages");
    } finally {
      setLoadingOlderMessages(false);
    }
  }

  async function loadNewerMessages() {
    if (loadingNewerMessages || !hasNewerMessages || messages.length === 0 || status !== "ready") return;
    const lastMessage = messages[messages.length - 1];

    setLoadingNewerMessages(true);
    try {
      const page = await loadConversationMessagesAfter(lastMessage.id);
      setMessages((current) => mergeMessageWindow(current, page.messages));
      setHasNewerMessages(page.hasNewer);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to load newer messages");
    } finally {
      setLoadingNewerMessages(false);
    }
  }

  function handleMessagesScroll() {
    const container = messagesContainerRef.current;
    if (!container) return;

    if (container.scrollTop < 80) void loadOlderMessages();

    const bottomDistance = container.scrollHeight - container.scrollTop - container.clientHeight;
    if (bottomDistance < 80) void loadNewerMessages();
    markLatestMessageReadIfSeen();
  }

  function isNearMessageListBottom(): boolean {
    const container = messagesContainerRef.current;
    if (!container) return true;
    return container.scrollHeight - container.scrollTop - container.clientHeight < 120;
  }

  function scrollAndHighlightMessage(messageId: string, highlight = true): boolean {
    const target = messageRefs.current.get(messageId);
    if (!target) return false;

    target.scrollIntoView({ block: "center", behavior: highlight ? "smooth" : "auto" });
    if (highlight) {
      setHighlightedMessageId(messageId);
      window.setTimeout(() => {
        setHighlightedMessageId((current) => (current === messageId ? null : current));
      }, 1_800);
    }
    return true;
  }

  function registerMessageElement(messageId: string, element: HTMLElement | null) {
    if (element) messageRefs.current.set(messageId, element);
    else messageRefs.current.delete(messageId);
  }

  function markLatestMessageReadIfSeen() {
    const latest = messages.at(-1);
    if (!latest || status !== "ready" || hasNewerMessages) return;
    if (document.visibilityState !== "visible" || !isNearMessageListBottom()) return;
    if (ownReadMarks.current.has(latest.id)) return;

    ownReadMarks.current.add(latest.id);
    void markConversationRead(latest.id).catch(() => ownReadMarks.current.delete(latest.id));
  }

  const canSend = status === "ready" && canPost && (draft.trim().length > 0 || pendingAttachments.length > 0);
  const unreadVisibleInList = firstUnreadMessageId ? messages.some((item) => item.id === firstUnreadMessageId) : false;
  const channelTitle = data.root.text?.trim() || "channel";

  return (
    <div className="conversation-layout" data-thread-open={activeThread !== null}>
      <div className="conversation-view">
        <div className="conversation-stage">
          {firstUnreadMessageId && unreadCount > 0 && !unreadVisibleInList && (
            <button
              className="jump-to-message jump-to-message-top"
              type="button"
              onClick={() => void jumpToMessage(firstUnreadMessageId, { clearUnread: false, highlight: true })}
            >
              <AppIcon icon={appIcons.arrowUp} size={14} />
              Jump to first unread ({unreadCount})
            </button>
          )}
          <div
            className="conversation-messages"
            aria-live="polite"
            ref={messagesContainerRef}
            onScroll={handleMessagesScroll}
          >
            {loadingOlderMessages && <div className="conversation-page-loader">Loading older messages</div>}
            {status === "connecting" && <div className="conversation-empty">Connecting…</div>}
            {status === "error" && <div className="error">{error}</div>}
            {status === "ready" && error && <div className="error">{error}</div>}
            {status === "ready" && !hasOlderMessages && (
              <header className="conversation-intro">
                <h1 className="conversation-intro-title">
                  <span className="conversation-intro-hash" aria-hidden="true">#</span>
                  {channelTitle}
                </h1>
                <p className="conversation-intro-subtitle">
                  This is the very beginning of the <strong>#{channelTitle}</strong> channel.
                </p>
              </header>
            )}
            {messages.map((message, index) => {
              const previous = index > 0 ? messages[index - 1] : null;
              const currentDay = localDayKey(message.insertedAt);
              const previousDay = previous ? localDayKey(previous.insertedAt) : null;
              const showDaySeparator = Boolean(message.insertedAt && currentDay && currentDay !== previousDay);
              const showUnreadDivider = Boolean(firstUnreadMessageId && message.id === firstUnreadMessageId && unreadCount > 0);
              const compact = !showDaySeparator && !showUnreadDivider && isCompactFollowUp(previous, message);

              return (
                <React.Fragment key={message.id}>
                  {showDaySeparator && message.insertedAt && (
                    <DaySeparator iso={message.insertedAt} />
                  )}
                  {showUnreadDivider && (
                    <div className="conversation-unread-divider" role="separator">
                      <span>New messages</span>
                    </div>
                  )}
                  <MessageRow
                    actorId={data.actor.id}
                    actorName={authorName(message, data)}
                    canAnswer={canPost}
                    canDelete={canDeleteAnyMessage || (canDeleteOwnMessage && message.authorId === data.actor.id)}
                    compact={compact}
                    copied={copiedMessageId === message.id}
                    highlighted={highlightedMessageId === message.id}
                    message={message}
                    registerElement={registerMessageElement}
                    onAnswer={answerMessage}
                    onCopyLink={copyMessageLink}
                    onDelete={deleteMessage}
                    onNavigateHref={onNavigateHref}
                    onReaction={(reaction, add) => toggleReaction(message, reaction, add)}
                  />
                </React.Fragment>
              );
            })}
            {loadingNewerMessages && <div className="conversation-page-loader">Loading newer messages</div>}
            <div ref={messagesEndRef} />
          </div>
          {hasNewerMessages && (
            <button
              className="jump-to-message jump-to-message-bottom"
              type="button"
              onClick={() => void jumpToLatest()}
            >
              <AppIcon icon={appIcons.arrowDown} size={14} />
              Jump to latest
            </button>
          )}
        </div>

        <form
          className="conversation-composer"
          onSubmit={(event) => {
            event.preventDefault();
            void sendMessage();
          }}
        >
          {attachOpen && (
            <AppAttachmentPicker
              disabled={status !== "ready" || !canPost}
              onAttach={(item) => {
                setPendingAttachments((current) =>
                  current.length < MAX_ATTACHMENTS ? [...current, item] : current,
                );
              }}
              onClose={() => setAttachOpen(false)}
            />
          )}
          {pendingAttachments.length > 0 && (
            <div className="composer-attachments">
              {pendingAttachments.map((item) => (
                <span className="composer-attachment-chip" key={item.id}>
                  <AppIcon icon={appIcons.window} size={13} />
                  <span>{item.label}</span>
                  <button
                    type="button"
                    aria-label={`Remove ${item.label}`}
                    onClick={() =>
                      setPendingAttachments((current) => current.filter((existing) => existing.id !== item.id))
                    }
                  >
                    <AppIcon icon={appIcons.close} size={12} />
                  </button>
                </span>
              ))}
            </div>
          )}
          <div className="conversation-composer-box">
            <MentionInput
              value={draft}
              mentions={draftMentions}
              disabled={status !== "ready" || !canPost}
              placeholder={`Message #${channelTitle}`}
              resourceId={data.root.id}
              workspaceId={data.workspace.id}
              onChange={(value, mentions) => {
                setDraft(value);
                setDraftMentions(mentions);
              }}
              onSubmit={() => void sendMessage()}
            />
            <div className="conversation-composer-toolbar">
              <div className="conversation-composer-tools">
                <button
                  type="button"
                  className="composer-icon-button"
                  disabled={status !== "ready" || !canPost || pendingAttachments.length >= MAX_ATTACHMENTS}
                  aria-expanded={attachOpen}
                  aria-label="Embed an interactive app"
                  title="Embed an interactive app"
                  onClick={() => setAttachOpen((open) => !open)}
                >
                  <AppIcon icon={appIcons.plus} size={16} />
                </button>
                <span className="composer-toolbar-divider" aria-hidden="true" />
                <div className="composer-format-toggle" role="group" aria-label="Message format">
                  <button
                    type="button"
                    aria-pressed={bodyFormat === "markdown"}
                    data-active={bodyFormat === "markdown"}
                    disabled={status !== "ready" || !canPost}
                    onClick={() => setBodyFormat("markdown")}
                  >
                    Markdown
                  </button>
                  <button
                    type="button"
                    aria-pressed={bodyFormat === "plain"}
                    data-active={bodyFormat === "plain"}
                    disabled={status !== "ready" || !canPost}
                    onClick={() => setBodyFormat("plain")}
                  >
                    Plain
                  </button>
                </div>
              </div>
              <button
                className="composer-send-button"
                type="submit"
                aria-label="Send message"
                title="Send message (Enter)"
                disabled={!canSend}
              >
                <AppIcon icon={appIcons.send} size={15} />
              </button>
            </div>
          </div>
        </form>
      </div>

      {activeThread && (
        <ThreadPanel
          canDeleteAnyMessage={canDeleteAnyMessage}
          canDeleteOwnMessage={canDeleteOwnMessage}
          canPost={canPost}
          data={data}
          thread={{
            ...activeThread,
            parentMessage:
              messages.find((message) => message.id === activeThread.parentMessage.id) ?? activeThread.parentMessage,
          }}
          token={token}
          onClose={() => setActiveThread(null)}
          onError={setError}
          onNavigateHref={onNavigateHref}
          onParentReaction={(reaction, add) => toggleReaction(activeThread.parentMessage, reaction, add)}
        />
      )}
    </div>
  );
}

function DaySeparator({ iso }: { iso: string }) {
  return (
    <div className="conversation-day-separator" role="separator">
      <span>{formatDayLabel(iso)}</span>
    </div>
  );
}

function ThreadPanel({
  canDeleteAnyMessage,
  canDeleteOwnMessage,
  canPost,
  data,
  thread,
  token,
  onClose,
  onError,
  onNavigateHref,
  onParentReaction,
}: {
  canDeleteAnyMessage: boolean;
  canDeleteOwnMessage: boolean;
  canPost: boolean;
  data: LocalSnapshot;
  thread: { conversation: ConversationSummary; parentMessage: ConversationMessage; targetReplyId?: string | null };
  token: string;
  onClose: () => void;
  onError: (error: string | null) => void;
  onNavigateHref?: (href: string) => void;
  onParentReaction: ToggleReaction;
}) {
  const [messages, setMessages] = React.useState<ConversationMessage[]>([]);
  const [draft, setDraft] = React.useState("");
  const [draftMentions, setDraftMentions] = React.useState<MessageMention[]>([]);
  const [bodyFormat, setBodyFormat] = React.useState<MessageBodyFormat>("markdown");
  const [hasOlderMessages, setHasOlderMessages] = React.useState(false);
  const [loadingOlderMessages, setLoadingOlderMessages] = React.useState(false);
  const [highlightedReplyId, setHighlightedReplyId] = React.useState<string | null>(null);
  const [status, setStatus] = React.useState<"connecting" | "ready" | "error">("connecting");
  const messagesContainerRef = React.useRef<HTMLDivElement | null>(null);
  const messagesEndRef = React.useRef<HTMLDivElement | null>(null);
  const replyRefs = React.useRef(new Map<string, HTMLElement>());
  const preservedScroll = React.useRef<{ height: number; top: number } | null>(null);
  const pendingScrollBottom = React.useRef(false);
  const pendingJumpReplyId = React.useRef<string | null>(null);
  const targetReplyIdRef = React.useRef<string | null>(thread.targetReplyId ?? null);
  targetReplyIdRef.current = thread.targetReplyId ?? null;
  const consumedReplyIdRef = React.useRef<string | null>(null);
  const lastMarkedRead = React.useRef<string | null>(null);

  function isNearThreadBottom(): boolean {
    const container = messagesContainerRef.current;
    if (!container) return true;
    return container.scrollHeight - container.scrollTop - container.clientHeight < 120;
  }

  function registerReplyElement(messageId: string, element: HTMLElement | null) {
    if (element) replyRefs.current.set(messageId, element);
    else replyRefs.current.delete(messageId);
  }

  function scrollAndHighlightReply(replyId: string): boolean {
    const target = replyRefs.current.get(replyId);
    if (!target) return false;
    target.scrollIntoView({ behavior: "smooth", block: "center" });
    setHighlightedReplyId(replyId);
    window.setTimeout(() => {
      setHighlightedReplyId((current) => (current === replyId ? null : current));
    }, 2_400);
    return true;
  }

  React.useEffect(() => {
    let active = true;
    lastMarkedRead.current = null;
    consumedReplyIdRef.current = null;
    pendingJumpReplyId.current = null;
    pendingScrollBottom.current = false;
    preservedScroll.current = null;
    setStatus("connecting");
    setMessages([]);
    setHighlightedReplyId(null);
    setDraft("");
    setDraftMentions([]);
    setHasOlderMessages(false);

    function showLatest(response: ConversationJoinResponse) {
      if (!active) return;
      const targetReply = targetReplyIdRef.current;
      if (targetReply) {
        consumedReplyIdRef.current = targetReply;
        if (response.messagePage.messages.some((item) => item.id === targetReply)) {
          pendingJumpReplyId.current = targetReply;
          setMessages(response.messagePage.messages);
          setHasOlderMessages(response.messagePage.hasOlder);
          setStatus("ready");
        } else {
          setMessages(response.messagePage.messages);
          setHasOlderMessages(response.messagePage.hasOlder);
          setStatus("ready");
          void loadThreadMessagesAround(targetReply)
            .then((page) => {
              if (!active) return;
              pendingJumpReplyId.current = targetReply;
              setMessages(page.messages);
              setHasOlderMessages(page.hasOlder);
            })
            .catch(() => {
              if (!active) return;
              pendingScrollBottom.current = true;
            });
        }
        return;
      }
      pendingScrollBottom.current = true;
      setMessages(response.messagePage.messages);
      setHasOlderMessages(response.messagePage.hasOlder);
      setStatus("ready");
    }

    joinThreadChannel(token, thread.conversation.id, {
      onMessageCreated: (message) => {
        if (isNearThreadBottom() || message.authorId === data.actor.id) {
          pendingScrollBottom.current = true;
        }
        setMessages((current) => appendMessage(current, message));
      },
      onMessageDeleted: (message) =>
        setMessages((current) => current.filter((existing) => existing.id !== message.id)),
      onReactionsChanged: (messageId, reactions) =>
        setMessages((current) => applyReactions(current, messageId, reactions)),
      onSnapshot: showLatest,
    }).catch((err) => {
      if (!active) return;
      onError(err instanceof Error ? err.message : "Failed to load thread");
      setStatus("error");
    });

    return () => {
      active = false;
    };
  }, [data.actor.id, onError, thread.conversation.id, token]);

  React.useEffect(() => {
    const latest = messages.at(-1);
    if (!latest || status !== "ready" || lastMarkedRead.current === latest.id) return;
    lastMarkedRead.current = latest.id;
    void markThreadRead(latest.id).catch(() => undefined);
  }, [messages, status]);

  async function sendReply() {
    const originalDraft = draft;
    const originalMentions = draftMentions;
    const { body, mentions } = prepareMentionMessage(draft, draftMentions);
    if (!body || status !== "ready" || !canPost) return;

    setDraft("");
    setDraftMentions([]);
    try {
      pendingScrollBottom.current = true;
      const message = await sendThreadMessage(body, mentions, { bodyFormat });
      setMessages((current) => appendMessage(current, message));
    } catch (err) {
      setDraft(originalDraft);
      setDraftMentions(originalMentions);
      onError(err instanceof Error ? err.message : "Failed to send reply");
    }
  }

  function toggleReplyReaction(message: ConversationMessage, reaction: ReactionEmoji, add: boolean) {
    changeMessageReaction("thread", message.id, reaction, add).then(
      (reactions) => setMessages((current) => applyReactions(current, message.id, reactions)),
      (err) => onError(err instanceof Error ? err.message : "Failed to change reaction"),
    );
  }

  async function deleteReply(message: ConversationMessage) {
    try {
      await deleteThreadMessage(message.id);
      setMessages((current) => current.filter((existing) => existing.id !== message.id));
    } catch (err) {
      onError(err instanceof Error ? err.message : "Failed to delete reply");
    }
  }

  React.useEffect(() => {
    const targetReply = thread.targetReplyId;
    if (status !== "ready" || !targetReply || consumedReplyIdRef.current === targetReply) return;
    consumedReplyIdRef.current = targetReply;
    if (!scrollAndHighlightReply(targetReply)) {
      void loadThreadMessagesAround(targetReply)
        .then((page) => {
          pendingJumpReplyId.current = targetReply;
          setMessages(page.messages);
          setHasOlderMessages(page.hasOlder);
        })
        .catch(() => undefined);
    }
  }, [thread.targetReplyId, status]);

  React.useLayoutEffect(() => {
    const container = messagesContainerRef.current;
    const scrollSnapshot = preservedScroll.current;
    if (container && scrollSnapshot) {
      container.scrollTop = container.scrollHeight - scrollSnapshot.height + scrollSnapshot.top;
      preservedScroll.current = null;
    }

    if (pendingJumpReplyId.current) {
      const targetId = pendingJumpReplyId.current;
      if (scrollAndHighlightReply(targetId)) {
        pendingJumpReplyId.current = null;
      }
      return;
    }

    if (pendingScrollBottom.current) {
      messagesEndRef.current?.scrollIntoView({ block: "end" });
      pendingScrollBottom.current = false;
    }
  }, [messages]);

  async function loadOlderReplies() {
    if (loadingOlderMessages || !hasOlderMessages || messages.length === 0 || status !== "ready") return;
    const firstMessage = messages[0];
    const container = messagesContainerRef.current;
    if (container) {
      preservedScroll.current = { height: container.scrollHeight, top: container.scrollTop };
    }

    setLoadingOlderMessages(true);
    try {
      const page = await loadThreadMessagesBefore(firstMessage.id);
      setMessages((current) => mergeMessageWindow(current, page.messages));
      setHasOlderMessages(page.hasOlder);
    } catch (err) {
      onError(err instanceof Error ? err.message : "Failed to load older replies");
    } finally {
      setLoadingOlderMessages(false);
    }
  }

  function handleRepliesScroll() {
    const container = messagesContainerRef.current;
    if (!container) return;

    if (container.scrollTop < 80) void loadOlderReplies();
  }

  return (
    <aside className="thread-panel">
      <header className="thread-panel-header">
        <strong>Thread</strong>
        <button type="button" aria-label="Close thread" onClick={onClose}>
          <AppIcon icon={appIcons.close} />
        </button>
      </header>
      <div className="thread-parent-message">
        <div className="message-gutter">
          <AuthorAvatar
            author={thread.parentMessage.author}
            authorId={thread.parentMessage.authorId}
            displayName={authorName(thread.parentMessage, data)}
            size="sm"
          />
        </div>
        <div className="message-main">
          <div className="conversation-message-meta">
            <AuthorLabel
              actorId={data.actor.id}
              author={thread.parentMessage.author}
              displayName={authorName(thread.parentMessage, data)}
            />
            {thread.parentMessage.insertedAt && (
              <time
                className="conversation-message-time"
                dateTime={thread.parentMessage.insertedAt}
                title={formatFullDateTime(thread.parentMessage.insertedAt)}
              >
                {formatMessageTime(thread.parentMessage.insertedAt)}
              </time>
            )}
          </div>
          <MessageBody message={thread.parentMessage} onNavigateHref={onNavigateHref} />
          <MessageAttachments message={thread.parentMessage} />
          {!thread.parentMessage.deletedAt && (
            <ReactionBar
              reactions={thread.parentMessage.reactions}
              actorId={data.actor.id}
              canReact={canPost}
              onToggle={onParentReaction}
            />
          )}
        </div>
      </div>
      <div className="thread-messages" ref={messagesContainerRef} onScroll={handleRepliesScroll}>
        {loadingOlderMessages && <div className="conversation-page-loader">Loading older replies</div>}
        {status === "connecting" && <div className="conversation-empty">Connecting…</div>}
        {status !== "connecting" && messages.length === 0 && (
          <div className="conversation-empty">No replies yet</div>
        )}
        {messages.map((message, index) => {
          const previous = index > 0 ? messages[index - 1] : null;
          const currentDay = localDayKey(message.insertedAt);
          const previousDay = previous ? localDayKey(previous.insertedAt) : null;
          const showDaySeparator = Boolean(message.insertedAt && currentDay && currentDay !== previousDay);
          const compact = !showDaySeparator && isCompactFollowUp(previous, message);

          return (
            <React.Fragment key={message.id}>
              {showDaySeparator && message.insertedAt && <DaySeparator iso={message.insertedAt} />}
              <ThreadMessageRow
                actorId={data.actor.id}
                actorName={authorName(message, data)}
                canReact={canPost}
                canDelete={canDeleteAnyMessage || (canDeleteOwnMessage && message.authorId === data.actor.id)}
                compact={compact}
                highlighted={highlightedReplyId === message.id}
                message={message}
                registerElement={registerReplyElement}
                onDelete={deleteReply}
                onNavigateHref={onNavigateHref}
                onReaction={(reaction, add) => toggleReplyReaction(message, reaction, add)}
              />
            </React.Fragment>
          );
        })}
        <div ref={messagesEndRef} />
      </div>
      <form
        className="thread-composer"
        onSubmit={(event) => {
          event.preventDefault();
          void sendReply();
        }}
      >
        <div className="conversation-composer-box">
          <MentionInput
            value={draft}
            mentions={draftMentions}
            disabled={status !== "ready" || !canPost}
            placeholder="Reply…"
            resourceId={thread.conversation.parentConversationId ?? data.root.id}
            workspaceId={data.workspace.id}
            onChange={(value, mentions) => {
              setDraft(value);
              setDraftMentions(mentions);
            }}
            onSubmit={() => void sendReply()}
          />
          <div className="conversation-composer-toolbar">
            <div className="composer-format-toggle" role="group" aria-label="Reply format">
              <button
                type="button"
                aria-pressed={bodyFormat === "markdown"}
                data-active={bodyFormat === "markdown"}
                disabled={status !== "ready" || !canPost}
                onClick={() => setBodyFormat("markdown")}
              >
                Markdown
              </button>
              <button
                type="button"
                aria-pressed={bodyFormat === "plain"}
                data-active={bodyFormat === "plain"}
                disabled={status !== "ready" || !canPost}
                onClick={() => setBodyFormat("plain")}
              >
                Plain
              </button>
            </div>
            <button
              className="composer-send-button"
              type="submit"
              aria-label="Send reply"
              title="Send reply (Enter)"
              disabled={status !== "ready" || !canPost || draft.trim().length === 0}
            >
              <AppIcon icon={appIcons.send} size={15} />
            </button>
          </div>
        </div>
      </form>
    </aside>
  );
}

function ThreadMessageRow({
  actorId,
  actorName,
  canDelete,
  canReact,
  compact,
  highlighted,
  message,
  registerElement,
  onDelete,
  onNavigateHref,
  onReaction,
}: {
  actorId: string;
  actorName: string;
  canDelete: boolean;
  canReact: boolean;
  compact: boolean;
  highlighted: boolean;
  message: ConversationMessage;
  registerElement: (messageId: string, element: HTMLElement | null) => void;
  onDelete: (message: ConversationMessage) => Promise<void>;
  onNavigateHref?: (href: string) => void;
  onReaction: ToggleReaction;
}) {
  return (
    <article
      ref={(el) => registerElement(message.id, el)}
      className="thread-message"
      data-compact={compact || undefined}
      data-highlighted={highlighted || undefined}
    >
      <div className="message-gutter">
        {compact ? (
          message.insertedAt && (
            <time
              className="message-compact-time"
              dateTime={message.insertedAt}
              title={formatFullDateTime(message.insertedAt)}
            >
              {formatMessageTime(message.insertedAt)}
            </time>
          )
        ) : (
          <AuthorAvatar author={message.author} authorId={message.authorId} displayName={actorName} size="sm" />
        )}
      </div>
      <div className="message-main">
        {!compact && (
          <div className="conversation-message-meta">
            <AuthorLabel actorId={actorId} author={message.author} displayName={actorName} />
            {message.insertedAt && (
              <time
                className="conversation-message-time"
                dateTime={message.insertedAt}
                title={formatFullDateTime(message.insertedAt)}
              >
                {formatMessageTime(message.insertedAt)}
              </time>
            )}
          </div>
        )}
        <MessageBody message={message} onNavigateHref={onNavigateHref} />
        <MessageAttachments message={message} />
        <ReactionBar reactions={message.reactions} actorId={actorId} canReact={canReact} onToggle={onReaction} />
      </div>
      {(canDelete || canReact) && (
        <div className="message-actions thread-message-actions">
          {canReact && <ReactionActions onReact={(reaction) => onReaction(reaction, true)} />}
          {canDelete && (
            <Menu
              aria-label="Reply actions"
              placement="bottom end"
              trigger={
                <TriggerButton className="message-action-icon" aria-label="Reply actions">
                  <AppIcon icon={appIcons.menu} size={18} />
                </TriggerButton>
              }
            >
              <MenuItem className="is-danger" onAction={() => void onDelete(message)}>
                <AppIcon icon={appIcons.trash} />
                Delete
              </MenuItem>
            </Menu>
          )}
        </div>
      )}
    </article>
  );
}

function MessageRow({
  actorId,
  actorName,
  canAnswer,
  canDelete,
  compact,
  copied,
  highlighted,
  message,
  registerElement,
  onAnswer,
  onCopyLink,
  onDelete,
  onNavigateHref,
  onReaction,
}: {
  actorId: string;
  actorName: string;
  canAnswer: boolean;
  canDelete: boolean;
  compact: boolean;
  copied: boolean;
  highlighted: boolean;
  message: ConversationMessage;
  registerElement: (messageId: string, element: HTMLElement | null) => void;
  onAnswer: (message: ConversationMessage) => Promise<void>;
  onCopyLink: (message: ConversationMessage) => Promise<void>;
  onDelete: (message: ConversationMessage) => Promise<void>;
  onNavigateHref?: (href: string) => void;
  onReaction: ToggleReaction;
}) {
  return (
    <article
      className="conversation-message"
      data-compact={compact || undefined}
      data-highlighted={highlighted}
      data-message-id={message.id}
      ref={(element) => registerElement(message.id, element)}
    >
      <div className="message-gutter">
        {compact ? (
          message.insertedAt && (
            <time
              className="message-compact-time"
              dateTime={message.insertedAt}
              title={formatFullDateTime(message.insertedAt)}
            >
              {formatMessageTime(message.insertedAt)}
            </time>
          )
        ) : (
          <AuthorAvatar author={message.author} authorId={message.authorId} displayName={actorName} size="md" />
        )}
      </div>
      <div className="message-main">
        {!compact && (
          <div className="conversation-message-meta">
            <AuthorLabel actorId={actorId} author={message.author} displayName={actorName} />
            {message.insertedAt && (
              <time
                className="conversation-message-time"
                dateTime={message.insertedAt}
                title={formatFullDateTime(message.insertedAt)}
              >
                {formatMessageTime(message.insertedAt)}
              </time>
            )}
            {copied && <span className="message-copied-badge">Link copied</span>}
          </div>
        )}
        {compact && copied && <span className="message-copied-badge">Link copied</span>}
        <MessageBody message={message} onNavigateHref={onNavigateHref} />
        <MessageAttachments message={message} />
        {!message.deletedAt && (
          <ReactionBar reactions={message.reactions} actorId={actorId} canReact={canAnswer} onToggle={onReaction} />
        )}
        {message.threadId && (
          <button className="message-thread-link" type="button" onClick={() => void onAnswer(message)}>
            <span className="message-thread-badge" aria-hidden="true">
              <AppIcon icon={appIcons.conversation} size={14} />
            </span>
            <span className="message-thread-count">{formatReplyCount(message.threadReplyCount ?? 0)}</span>
            {(message.threadUnreadCount ?? 0) > 0 && (
              <span className="message-thread-unread">
                {(message.threadUnreadCount ?? 0) > 99 ? "99+" : message.threadUnreadCount} new
              </span>
            )}
            <span className="message-thread-hint">View thread</span>
            <AppIcon className="message-thread-chevron" icon={appIcons.chevronRight} size={14} />
          </button>
        )}
      </div>
      {!message.deletedAt && (
        <div className="message-actions">
          {canAnswer && <ReactionActions onReact={(reaction) => onReaction(reaction, true)} />}
          {canAnswer && (
            <button
              className="message-action-icon"
              type="button"
              aria-label="Reply in thread"
              title="Reply in thread"
              onClick={() => void onAnswer(message)}
            >
              <AppIcon icon={appIcons.conversation} size={17} />
            </button>
          )}
          <Menu
            aria-label="Message actions"
            placement="bottom end"
            trigger={
              <TriggerButton className="message-action-icon" aria-label="Message actions">
                <AppIcon icon={appIcons.menu} size={18} />
              </TriggerButton>
            }
          >
            <MenuItem onAction={() => void onCopyLink(message)}>
              <AppIcon icon={appIcons.link} />
              Copy link
            </MenuItem>
            {canDelete && (
              <MenuItem className="is-danger" onAction={() => void onDelete(message)}>
                <AppIcon icon={appIcons.trash} />
                Delete
              </MenuItem>
            )}
          </Menu>
        </div>
      )}
    </article>
  );
}

function applyReactions(
  messages: ConversationMessage[],
  messageId: string,
  reactions: MessageReaction[],
): ConversationMessage[] {
  if (!messages.some((message) => message.id === messageId)) return messages;
  return messages.map((message) => (message.id === messageId ? { ...message, reactions } : message));
}

function appendMessage(messages: ConversationMessage[], message: ConversationMessage): ConversationMessage[] {
  if (messages.some((existing) => existing.id === message.id)) return messages;
  return [...messages, message];
}

/** A deleted message stays, without its content, as long as its thread has replies to reach. */
function applyMessageDeleted(messages: ConversationMessage[], deleted: ConversationMessage): ConversationMessage[] {
  return messages.flatMap((message) => {
    if (message.id !== deleted.id) return [message];
    if (!message.threadReplyCount) return [];
    return [
      {
        ...deleted,
        threadId: message.threadId,
        threadReplyCount: message.threadReplyCount,
        threadUnreadCount: message.threadUnreadCount,
        threadLastReadAt: message.threadLastReadAt,
      },
    ];
  });
}

function mergeMessageWindow(
  messages: ConversationMessage[],
  loadedMessages: ConversationMessage[],
): ConversationMessage[] {
  const merged = new Map(messages.map((message) => [message.id, message]));
  for (const message of loadedMessages) {
    merged.set(message.id, { ...merged.get(message.id), ...message });
  }

  return Array.from(merged.values()).sort(compareMessages);
}

function compareMessages(left: ConversationMessage, right: ConversationMessage): number {
  const leftTime = left.insertedAt ? Date.parse(left.insertedAt) : 0;
  const rightTime = right.insertedAt ? Date.parse(right.insertedAt) : 0;
  if (leftTime !== rightTime) return leftTime - rightTime;
  return left.id.localeCompare(right.id);
}

function applyThreadSummary(messages: ConversationMessage[], thread: ThreadSummary): ConversationMessage[] {
  return messages.flatMap((message) => {
    if (message.id !== thread.parentMessageId) return [message];
    if (message.deletedAt && thread.replyCount === 0) return [];
    return [{ ...message, threadId: thread.threadId, threadReplyCount: thread.replyCount }];
  });
}

/** The event carries the summary everyone gets; what's unread is this user's own to count. */
function countThreadChange(
  messages: ConversationMessage[],
  thread: ThreadSummary,
  change: ThreadChange,
  actorId: string,
): ConversationMessage[] {
  if (change.message.authorId === actorId) return messages;

  return messages.map((message) => {
    if (message.id !== thread.parentMessageId) return message;
    const unread = message.threadUnreadCount ?? 0;
    if (change.type === "message.created") return { ...message, threadUnreadCount: unread + 1 };

    const wasUnread = !message.threadLastReadAt || (change.message.insertedAt ?? "") > message.threadLastReadAt;
    return wasUnread ? { ...message, threadUnreadCount: Math.max(0, unread - 1) } : message;
  });
}

function applyThreadRead(messages: ConversationMessage[], threadId: string, lastReadAt: string): ConversationMessage[] {
  if (!messages.some((message) => message.threadId === threadId)) return messages;
  return messages.map((message) =>
    message.threadId === threadId ? { ...message, threadUnreadCount: 0, threadLastReadAt: lastReadAt } : message,
  );
}

function authorName(message: ConversationMessage, data: LocalSnapshot): string {
  if (message.authorId === data.actor.id) return data.actor.name;
  return message.author?.name || "Former member";
}

function formatMessageTime(value: string): string {
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return value;

  return new Intl.DateTimeFormat(undefined, {
    hour: "2-digit",
    minute: "2-digit",
  }).format(date);
}

function formatReplyCount(count: number): string {
  return count === 1 ? "1 reply" : `${count} replies`;
}
