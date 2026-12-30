import React from "react";
import ReactMarkdown, { type Components } from "react-markdown";
import remarkGfm from "remark-gfm";
import {
  authorInitials,
  avatarToneIndex,
  isSafeHref,
  replaceMentionsWithSentinels,
  splitSentinelText,
  tokenizePlainTextUrls,
} from "../conversationHelpers.mjs";
import { useCustomEmojis } from "../emoji";
import { cageFrameDocument, frameDocument } from "../htmlFrame.mjs";
import { appIcons } from "../icons";
import {
  errorMessage,
  tableService,
  type AppEmbedAttachment,
  type ConversationMessage,
  type HtmlAttachment,
  type MessageMention,
} from "../services";
import { AppFrame, useAppDescription } from "./AppFrame";
import { AppIcon } from "./AppIcon";
import { appTheme, useFrameSizing, useFrameThemeSync } from "./HtmlPage";
import { InlineCustomEmoji } from "./PageIcon";

const MARKDOWN_PLUGINS = [remarkGfm];

export type PendingAttachment = {
  id: string;
  label: string;
  attachment: AppEmbedAttachment;
};

/**
 * Renders a message body as either Markdown (with safe links, GFM, `@mentions`, and `:custom_emoji:`)
 * or plain text (with preserved newlines, auto-linked safe URLs, `@mentions`, and `:custom_emoji:`).
 */
export function MessageBody({
  message,
  onNavigateHref,
}: {
  message: ConversationMessage;
  onNavigateHref?: (href: string) => void;
}) {
  if (message.deletedAt) return <p className="message-deleted">This message was deleted</p>;
  if (message.bodyFormat === "markdown") {
    return <MarkdownMessageBody body={message.body} mentions={message.mentions} onNavigateHref={onNavigateHref} />;
  }
  return <PlainMessageBody body={message.body} mentions={message.mentions} onNavigateHref={onNavigateHref} />;
}

/** Memoized, as is the Markdown one: the conversation renders again on every key typed in its composer. */
const PlainMessageBody = React.memo(function PlainMessageBody({
  body,
  mentions,
  onNavigateHref,
}: {
  body: string;
  mentions: readonly MessageMention[];
  onNavigateHref?: (href: string) => void;
}) {
  const sorted = [...(mentions ?? [])]
    .filter((mention) => mention.start >= 0 && mention.length > 0 && mention.start + mention.length <= body.length)
    .sort((left, right) => left.start - right.start);
  const parts: React.ReactNode[] = [];
  let cursor = 0;

  for (const mention of sorted) {
    if (mention.start < cursor) continue;
    if (mention.start > cursor) {
      parts.push(
        <PlainTextWithLinks
          key={`text:${cursor}`}
          text={body.slice(cursor, mention.start)}
          onNavigateHref={onNavigateHref}
        />,
      );
    }
    parts.push(
      <span className="message-mention" data-user-id={mention.userId} key={`${mention.userId}:${mention.start}`}>
        @{mention.name}
      </span>,
    );
    cursor = mention.start + mention.length;
  }
  if (cursor < body.length) {
    parts.push(
      <PlainTextWithLinks key={`text:${cursor}`} text={body.slice(cursor)} onNavigateHref={onNavigateHref} />,
    );
  }

  return <p className="message-body message-plain">{parts}</p>;
});

function PlainTextWithLinks({
  text,
  onNavigateHref,
}: {
  text: string;
  onNavigateHref?: (href: string) => void;
}) {
  const parts = React.useMemo(() => tokenizePlainTextUrls(text), [text]);
  return (
    <>
      {parts.map((part, index) => {
        if (part.kind === "text") return <WithCustomEmoji key={index} text={part.value} />;
        return (
          <MessageLink key={index} href={part.href} onNavigateHref={onNavigateHref}>
            {part.label}
          </MessageLink>
        );
      })}
    </>
  );
}

const MarkdownMessageBody = React.memo(function MarkdownMessageBody({
  body,
  mentions,
  onNavigateHref,
}: {
  body: string;
  mentions: readonly MessageMention[];
  onNavigateHref?: (href: string) => void;
}) {
  const { text, tokens } = React.useMemo(() => replaceMentionsWithSentinels(body, mentions), [body, mentions]);

  const decorate = React.useCallback(
    (children: React.ReactNode): React.ReactNode => decorateMarkdownChildren(children, tokens),
    [tokens],
  );

  const components = React.useMemo<Components>(
    () => ({
      p: ({ children }) => <p>{decorate(children)}</p>,
      li: ({ children }) => <li>{decorate(children)}</li>,
      blockquote: ({ children }) => <blockquote>{decorate(children)}</blockquote>,
      strong: ({ children }) => <strong>{decorate(children)}</strong>,
      em: ({ children }) => <em>{decorate(children)}</em>,
      del: ({ children }) => <del>{decorate(children)}</del>,
      h1: ({ children }) => <h1>{decorate(children)}</h1>,
      h2: ({ children }) => <h2>{decorate(children)}</h2>,
      h3: ({ children }) => <h3>{decorate(children)}</h3>,
      h4: ({ children }) => <h4>{decorate(children)}</h4>,
      h5: ({ children }) => <h5>{decorate(children)}</h5>,
      h6: ({ children }) => <h6>{decorate(children)}</h6>,
      td: ({ children }) => <td>{decorate(children)}</td>,
      th: ({ children }) => <th>{decorate(children)}</th>,
      a: ({ href, children }) => {
        const content = decorate(children);
        if (!href || !isSafeHref(href)) return <span>{content}</span>;
        return (
          <MessageLink href={href} onNavigateHref={onNavigateHref}>
            {content}
          </MessageLink>
        );
      },
      table: ({ children }) => (
        <div className="message-md-table">
          <table>{children}</table>
        </div>
      ),
    }),
    [decorate, onNavigateHref],
  );

  return (
    <div className="message-body message-markdown">
      <ReactMarkdown remarkPlugins={MARKDOWN_PLUGINS} components={components}>
        {text}
      </ReactMarkdown>
    </div>
  );
});

function decorateMarkdownChildren(
  children: React.ReactNode,
  tokens: Map<string, MessageMention>,
): React.ReactNode {
  return React.Children.map(children, (child, index) => {
    if (typeof child === "string") {
      const parts = splitSentinelText(child, tokens);
      return parts.map((part, partIndex) =>
        part.kind === "mention" ? (
          <span
            className="message-mention"
            data-user-id={part.mention.userId}
            key={`${part.key}:${partIndex}`}
          >
            @{part.mention.name}
          </span>
        ) : (
          <WithCustomEmoji key={`${index}:${partIndex}`} text={part.value} />
        ),
      );
    }
    return child;
  });
}

function MessageLink({
  href,
  children,
  onNavigateHref,
}: {
  href: string;
  children: React.ReactNode;
  onNavigateHref?: (href: string) => void;
}) {
  const internalPath = extractInternalPath(href);
  if (internalPath && onNavigateHref) {
    return (
      <a
        href={internalPath}
        className="message-link"
        onClick={(event) => {
          if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || event.button !== 0) return;
          event.preventDefault();
          onNavigateHref(internalPath);
        }}
      >
        {children}
      </a>
    );
  }
  return (
    <a href={href} className="message-link" target="_blank" rel="noopener noreferrer">
      {children}
    </a>
  );
}

function extractInternalPath(href: string): string | null {
  if (/^\/p\/[^/?#]+/.test(href)) return href;
  try {
    const parsed = new URL(href);
    if (parsed.origin === window.location.origin && /^\/p\/[^/?#]+/.test(parsed.pathname)) {
      return `${parsed.pathname}${parsed.search}${parsed.hash}`;
    }
  } catch {
    return null;
  }
  return null;
}

/** Text with the workspace's custom emoji, written `:name:`, as their images. */
function WithCustomEmoji({ text }: { text: string }) {
  const emojis = useCustomEmojis((state) => state.emojis);
  if (emojis.length === 0 || !text.includes(":")) return <>{text}</>;
  const byName = new Map(emojis.map((emoji) => [emoji.name, emoji]));
  return (
    <>
      {text.split(/(:[a-z0-9_+-]+:)/).map((part, index) => {
        const emoji = index % 2 === 1 ? byName.get(part.slice(1, -1)) : undefined;
        return emoji ? <InlineCustomEmoji key={index} id={emoji.id} label={part} /> : part;
      })}
    </>
  );
}

/** Rounded-square Slack-style author avatar with image or deterministic tinted initials. */
export function AuthorAvatar({
  author,
  authorId,
  displayName,
  size = "md",
}: {
  author: ConversationMessage["author"];
  authorId: string;
  displayName: string;
  size?: "sm" | "md";
}) {
  const tone = avatarToneIndex(authorId || displayName);
  return (
    <span className={`message-avatar message-avatar-${size}`} data-tone={tone} aria-hidden="true">
      {author?.avatar ? <img src={author.avatar} alt="" /> : authorInitials(displayName)}
    </span>
  );
}

/** Author name with a lightweight hover/focus profile card (no email exposed). */
export function AuthorLabel({
  actorId,
  author,
  displayName,
}: {
  actorId: string;
  author: ConversationMessage["author"];
  displayName: string;
}) {
  const roleLabel =
    author?.id === actorId
      ? "You"
      : author?.agent
        ? "Agent"
        : author?.app
          ? "App"
          : author
            ? "Member"
            : "Former member";
  const tone = avatarToneIndex(author?.id ?? displayName);

  return (
    <span className="message-author">
      <strong className="message-author-name" tabIndex={0}>
        {displayName}
      </strong>
      <span className="message-author-card" role="tooltip">
        <span className="message-author-avatar" data-tone={tone} aria-hidden="true">
          {author?.avatar ? <img src={author.avatar} alt="" /> : authorInitials(displayName)}
        </span>
        <span className="message-author-details">
          <span className="message-author-fullname">{displayName}</span>
          <span className="message-author-role">{roleLabel}</span>
        </span>
      </span>
    </span>
  );
}

/** Renders rich message attachments (interactive embedded apps and sandboxed HTML cards). */
export function MessageAttachments({ message }: { message: ConversationMessage }) {
  if (message.deletedAt || !message.attachments || message.attachments.length === 0) return null;

  return (
    <div className="message-attachments">
      {message.attachments.map((attachment, index) => (
        <LazyAttachment
          key={
            attachment.type === "app_embed"
              ? `app:${attachment.appId}:${attachment.entry ?? "main"}:${index}`
              : `html:${index}`
          }
          fallbackHeight={attachment.height ?? 140}
        >
          {attachment.type === "app_embed" ? (
            <AppEmbedAttachmentCard messageId={message.id} attachment={attachment} />
          ) : (
            <HtmlAttachmentCard attachment={attachment} />
          )}
        </LazyAttachment>
      ))}
    </div>
  );
}

function LazyAttachment({ fallbackHeight, children }: { fallbackHeight: number; children: React.ReactNode }) {
  const hostRef = React.useRef<HTMLDivElement>(null);
  const [visible, setVisible] = React.useState(() => typeof IntersectionObserver === "undefined");

  React.useEffect(() => {
    if (visible) return;
    const node = hostRef.current;
    if (!node) return;
    const observer = new IntersectionObserver(
      (entries) => {
        if (entries.some((entry) => entry.isIntersecting)) {
          setVisible(true);
          observer.disconnect();
        }
      },
      { rootMargin: "240px 0px" },
    );
    observer.observe(node);
    return () => observer.disconnect();
  }, [visible]);

  return (
    <div ref={hostRef} className="message-attachment-slot">
      {visible ? children : <div className="message-attachment-placeholder" style={{ height: Math.min(fallbackHeight, 320) }} />}
    </div>
  );
}

function AppEmbedAttachmentCard({
  messageId,
  attachment,
}: {
  messageId: string;
  attachment: AppEmbedAttachment;
}) {
  const entry = attachment.entry || "main";
  const { app, error } = useAppDescription(attachment.appId, entry, messageId);
  const html = app ? (app.ui[entry] ?? (app.canEmbed ? app.ui.main : undefined) ?? "") : "";

  return (
    <div className="message-attachment-card message-attachment-app">
      <div className="message-attachment-header">
        <AppIcon icon={appIcons.window} size={14} />
        <span className="message-attachment-title">{app?.name ?? "App"}</span>
        {entry !== "main" && <span className="message-attachment-badge">{entry}</span>}
      </div>
      {error ? (
        <p className="message-attachment-error">{error}</p>
      ) : !app ? (
        <p className="message-attachment-loading">Loading app…</p>
      ) : html === "" ? (
        <p className="message-attachment-error">This app has no UI bundle for entry “{entry}”.</p>
      ) : (
        <AppFrame
          appId={app.id}
          embedBlockId={messageId}
          html={html}
          entry={entry}
          props={(attachment.props as Record<string, unknown> | undefined) ?? {}}
          canEdit={app.canEdit}
          canManage={app.canManage}
          groups={app.groups}
          allowExternalImages={app.allowExternalImages === true}
          fixedHeight={attachment.height ?? null}
          hasFixedHeight={attachment.height != null}
          minHeight={60}
        />
      )}
    </div>
  );
}

function HtmlAttachmentCard({ attachment }: { attachment: HtmlAttachment }) {
  const frame = React.useRef<HTMLIFrameElement>(null);
  const box = React.useRef<HTMLDivElement>(null);
  const [page, setPage] = React.useState<string | null>(null);
  const initialHeight = attachment.height ?? 160;
  const { height: autoHeight, ready } = useFrameSizing(frame, initialHeight, page);

  React.useLayoutEffect(() => {
    setPage(cageFrameDocument(frameDocument(attachment.html, { theme: appTheme(box.current) })));
  }, [attachment.html]);

  useFrameThemeSync(frame, box, page !== null);

  const displayHeight = attachment.height ?? Math.min(autoHeight, 640);

  return (
    <div ref={box} className="message-attachment-card message-attachment-html">
      {attachment.title && (
        <div className="message-attachment-header">
          <AppIcon icon={appIcons.code} size={14} />
          <span className="message-attachment-title">{attachment.title}</span>
        </div>
      )}
      <div className={`html-frame${ready ? " is-ready" : " is-pending"}`} style={{ height: displayHeight }}>
        {page !== null && (
          <iframe
            ref={frame}
            title={attachment.title || "Message card"}
            sandbox="allow-scripts allow-forms"
            srcDoc={page}
          />
        )}
      </div>
    </div>
  );
}

/** Inline popover picker for attaching an interactive app embed to a message. */
export function AppAttachmentPicker({
  disabled,
  onAttach,
  onClose,
}: {
  disabled: boolean;
  onAttach: (pending: PendingAttachment) => void;
  onClose: () => void;
}) {
  const [apps, setApps] = React.useState<readonly { id: string; name: string }[] | null>(null);
  const [selectedId, setSelectedId] = React.useState("");
  const [entries, setEntries] = React.useState<readonly string[]>(["main"]);
  const [selectedEntry, setSelectedEntry] = React.useState("main");
  const [loadingEntries, setLoadingEntries] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  React.useEffect(() => {
    let active = true;
    tableService.listApps().then(
      (loaded) => active && setApps(loaded),
      (reason) => active && setError(errorMessage(reason)),
    );
    return () => {
      active = false;
    };
  }, []);

  React.useEffect(() => {
    if (!selectedId) {
      setEntries(["main"]);
      setSelectedEntry("main");
      return;
    }
    let active = true;
    setLoadingEntries(true);
    setError(null);
    tableService.describeApp(selectedId).then(
      (description) => {
        if (!active) return;
        const available = description.entries.length > 0 ? description.entries : ["main"];
        setEntries(available);
        setSelectedEntry(available.includes("main") ? "main" : available[0]);
      },
      (reason) => {
        if (!active) return;
        setEntries(["main"]);
        setSelectedEntry("main");
        setError(errorMessage(reason));
      },
    ).finally(() => {
      if (active) setLoadingEntries(false);
    });
    return () => {
      active = false;
    };
  }, [selectedId]);

  function handleAttach() {
    const app = apps?.find((item) => item.id === selectedId);
    if (!app) return;
    onAttach({
      id: `${app.id}:${selectedEntry}:${Date.now()}`,
      label: selectedEntry === "main" ? app.name : `${app.name} (${selectedEntry})`,
      attachment: {
        type: "app_embed",
        appId: app.id,
        entry: selectedEntry,
        props: {},
      },
    });
    onClose();
  }

  return (
    <div
      className="composer-attach-popover"
      role="dialog"
      aria-label="Attach app"
      onKeyDown={(event) => {
        if (event.key === "Escape") {
          event.preventDefault();
          onClose();
        }
      }}
    >
      <div className="composer-attach-header">
        <span>Embed an app</span>
        <button type="button" className="composer-attach-close" aria-label="Close" onClick={onClose}>
          <AppIcon icon={appIcons.close} size={14} />
        </button>
      </div>
      {error && <p className="composer-attach-error">{error}</p>}
      {apps && apps.length === 0 ? (
        <p className="composer-attach-empty">No apps available to embed (requires share access on an app).</p>
      ) : (
        <div className="composer-attach-controls">
          <select
            aria-label="Choose app"
            value={selectedId}
            disabled={disabled || apps === null}
            onChange={(event) => setSelectedId(event.currentTarget.value)}
          >
            <option value="">{apps === null ? "Loading apps…" : "Choose an app"}</option>
            {(apps ?? []).map((app) => (
              <option key={app.id} value={app.id}>
                {app.name}
              </option>
            ))}
          </select>
          {selectedId && entries.length > 1 && (
            <select
              aria-label="Choose view entry"
              value={selectedEntry}
              disabled={disabled || loadingEntries}
              onChange={(event) => setSelectedEntry(event.currentTarget.value)}
            >
              {entries.map((entry) => (
                <option key={entry} value={entry}>
                  {entry}
                </option>
              ))}
            </select>
          )}
          <button
            type="button"
            className="composer-attach-confirm"
            disabled={disabled || !selectedId || loadingEntries}
            onClick={handleAttach}
          >
            Attach
          </button>
        </div>
      )}
    </div>
  );
}
