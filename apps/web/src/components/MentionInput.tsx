import React from "react";
import { rememberEmoji, searchEmoji, type EmojiSuggestion } from "../emoji";
import { peopleService, type MessageMention, type PersonCard } from "../services";
import { SuggestionList } from "./RichText";

type Suggestion = { kind: "person"; person: PersonCard } | EmojiSuggestion;

type MentionInputProps = {
  disabled?: boolean;
  mentions: MessageMention[];
  placeholder: string;
  resourceId: string;
  value: string;
  workspaceId: string;
  onChange(value: string, mentions: MessageMention[]): void;
  onSubmit?(): void;
};

export function MentionInput(props: MentionInputProps) {
  const { disabled, mentions, placeholder, resourceId, value, workspaceId, onChange, onSubmit } = props;
  const inputRef = React.useRef<HTMLTextAreaElement>(null);
  // `@name` picks a person, `:name` an emoji (the `:` after a space or at the start, so a time like 10:30 doesn't).
  const [token, setToken] = React.useState<{ trigger: "@" | ":"; start: number; query: string } | null>(null);
  const [suggestions, setSuggestions] = React.useState<Suggestion[]>([]);
  const [activeIndex, setActiveIndex] = React.useState(0);

  React.useLayoutEffect(() => {
    const el = inputRef.current;
    if (!el) return;
    el.style.height = "auto";
    el.style.height = `${Math.min(el.scrollHeight, 160)}px`;
  }, [value]);

  React.useEffect(() => {
    setSuggestions([]);
    if (!token) return;

    const controller = new AbortController();
    const found = (items: Suggestion[]) => {
      if (controller.signal.aborted) return;
      setSuggestions(items);
      setActiveIndex(0);
    };
    const timeout = window.setTimeout(() => {
      if (token.trigger === ":") {
        void searchEmoji(token.query).then(found, () => undefined);
        return;
      }
      void peopleService.search(workspaceId, resourceId, token.query, controller.signal)
        .then((result) => found(result.map((person) => ({ kind: "person", person }))))
        .catch(() => undefined);
    }, token.trigger === ":" ? 0 : 120);

    return () => {
      window.clearTimeout(timeout);
      controller.abort();
    };
  }, [resourceId, token?.trigger, token?.query, token?.start, workspaceId]);

  function updateToken(input: HTMLTextAreaElement) {
    const cursor = input.selectionStart ?? input.value.length;
    const before = input.value.slice(0, cursor);
    const match = /(?:^|\s)(@)([^\s@]*)$/.exec(before) ?? /(?:^|\s)(:)([a-z0-9_+-]{1,30})$/i.exec(before);
    setToken(match ? { trigger: match[1] as "@" | ":", start: cursor - match[2].length - 1, query: match[2] } : null);
  }

  function select(item: Suggestion) {
    if (!token) return;
    const input = inputRef.current;
    const cursor = input?.selectionStart ?? token.start + token.query.length + 1;
    // A custom emoji stays `:name:` in the message's text and shows as its image.
    const inserted = item.kind === "person" ? `@${item.person.name}` : item.kind === "emoji" ? item.unicode : `:${item.name}:`;
    const spacer = item.kind === "person" ? " " : "";
    if (item.kind !== "person") rememberEmoji(item.kind === "emoji" ? item.unified : item.id);
    const nextValue = `${value.slice(0, token.start)}${inserted}${spacer}${value.slice(cursor)}`;
    const removedLength = cursor - token.start;
    const delta = inserted.length + spacer.length - removedLength;
    let nextMentions = mentions
      .filter((mention) => mention.start + mention.length <= token.start || mention.start >= cursor)
      .map((mention) => mention.start >= cursor ? { ...mention, start: mention.start + delta } : mention);
    if (item.kind === "person") {
      nextMentions = nextMentions.concat({ userId: item.person.id, start: token.start, length: inserted.length, name: item.person.name, avatar: item.person.avatar });
    }

    onChange(nextValue, nextMentions.sort((left, right) => left.start - right.start));
    setToken(null);
    setSuggestions([]);
    requestAnimationFrame(() => {
      const nextCursor = token.start + inserted.length + spacer.length;
      inputRef.current?.focus();
      inputRef.current?.setSelectionRange(nextCursor, nextCursor);
    });
  }

  return (
    <span className="mention-input">
      <textarea
        ref={inputRef}
        rows={1}
        value={value}
        disabled={disabled}
        placeholder={placeholder}
        role="combobox"
        aria-autocomplete="list"
        aria-expanded={token !== null && suggestions.length > 0}
        onChange={(event) => {
          const nextValue = event.currentTarget.value;
          onChange(nextValue, reconcileMentions(value, nextValue, mentions));
          updateToken(event.currentTarget);
        }}
        onClick={(event) => updateToken(event.currentTarget)}
        onKeyDown={(event) => {
          if (token && suggestions.length > 0) {
            // Emoji are a row: left and right move along it too.
            const emojiRow = suggestions[0].kind !== "person";
            if (event.key === "ArrowDown" || event.key === "ArrowUp" || (emojiRow && (event.key === "ArrowRight" || event.key === "ArrowLeft"))) {
              event.preventDefault();
              const direction = event.key === "ArrowDown" || event.key === "ArrowRight" ? 1 : -1;
              setActiveIndex((index) => (index + direction + suggestions.length) % suggestions.length);
            } else if (event.key === "Enter" || event.key === "Tab") {
              event.preventDefault();
              select(suggestions[activeIndex]);
            } else if (event.key === "Escape") {
              event.preventDefault();
              setToken(null);
            }
            return;
          }
          if (event.key === "Enter" && !event.shiftKey && !event.nativeEvent.isComposing && onSubmit) {
            event.preventDefault();
            onSubmit();
          }
        }}
      />
      {token && suggestions.length > 0 && (
        <SuggestionList items={suggestions} active={activeIndex} className="" onPick={select} />
      )}
    </span>
  );
}

export function prepareMentionMessage(value: string, mentions: MessageMention[]) {
  const leading = value.length - value.trimStart().length;
  const body = value.trim();
  return {
    body,
    mentions: mentions
      .filter((mention) => mention.start >= leading && mention.start + mention.length <= leading + body.length)
      .map((mention) => ({ ...mention, start: mention.start - leading })),
  };
}

function reconcileMentions(previous: string, next: string, mentions: MessageMention[]): MessageMention[] {
  let prefix = 0;
  while (prefix < previous.length && prefix < next.length && previous[prefix] === next[prefix]) prefix += 1;
  let suffix = 0;
  while (
    suffix < previous.length - prefix && suffix < next.length - prefix &&
    previous[previous.length - suffix - 1] === next[next.length - suffix - 1]
  ) suffix += 1;

  const removedEnd = previous.length - suffix;
  const delta = next.length - previous.length;
  return mentions
    .filter((mention) => mention.start + mention.length <= prefix || mention.start >= removedEnd)
    .map((mention) => mention.start >= removedEnd ? { ...mention, start: mention.start + delta } : mention);
}
