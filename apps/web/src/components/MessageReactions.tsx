import React from "react";
import { quickReactions, useCustomEmoji, type QuickReaction } from "../emoji";
import { appIcons } from "../icons";
import type { MessageReaction, ReactionEmoji } from "../services";
import { AppIcon } from "./AppIcon";
import { EmojiPicker } from "./EmojiPicker";
import { Popover, TriggerButton } from "./overlays";

/** Adds (`add`) or takes off this user's reaction. */
export type ToggleReaction = (reaction: ReactionEmoji, add: boolean) => void;

/** The reactions under a message: each emoji with its count, the user's own highlighted. */
export function ReactionBar({ reactions, actorId, canReact, onToggle }: {
  reactions: readonly MessageReaction[] | undefined;
  actorId: string;
  canReact: boolean;
  onToggle: ToggleReaction;
}) {
  if (!reactions?.length) return null;
  return <div className="message-reactions">
    {reactions.map((reaction) => {
      const mine = reaction.userIds.includes(actorId);
      const emoji: ReactionEmoji = reaction.customEmojiId ? { customEmojiId: reaction.customEmojiId } : { emoji: reaction.emoji ?? "" };
      return <ReactionChip
        key={reaction.customEmojiId ?? reaction.emoji}
        reaction={reaction}
        mine={mine}
        disabled={!canReact && !mine}
        onClick={() => onToggle(emoji, !mine)}
      />;
    })}
    {canReact && <ReactionPicker onPick={(reaction) => onToggle(reaction, true)}>
      <TriggerButton className="message-reaction message-reaction-add" aria-label="Add reaction">
        <AppIcon icon={appIcons.emojiHappy} size={16} />
      </TriggerButton>
    </ReactionPicker>}
  </div>;
}

function ReactionChip({ reaction, mine, disabled, onClick }: { reaction: MessageReaction; mine: boolean; disabled: boolean; onClick(): void }) {
  const custom = useCustomEmoji(reaction.customEmojiId);
  // A custom emoji deleted meanwhile; its reactions went with it.
  if (reaction.customEmojiId && !custom) return null;
  const label = custom ? `:${custom.emoji.name}:` : reaction.emoji ?? "";
  return <button
    type="button"
    className="message-reaction"
    data-mine={mine || undefined}
    aria-pressed={mine}
    aria-label={`${label} ${reaction.count}`}
    title={reaction.userNames.join(", ")}
    disabled={disabled}
    onClick={onClick}
  >
    <ReactionEmojiView emoji={reaction.emoji} customUrl={custom?.url ?? null} />
    <span className="message-reaction-count">{reaction.count}</span>
  </button>;
}

function ReactionEmojiView({ emoji, customUrl }: { emoji: string | null; customUrl: string | null }) {
  if (emoji) return <span className="message-reaction-emoji">{emoji}</span>;
  return customUrl ? <img className="message-reaction-image" src={customUrl} alt="" /> : <span className="message-reaction-image" />;
}

/** The most used emoji and the picker, among a message's actions. */
export function ReactionActions({ onReact }: { onReact(reaction: ReactionEmoji): void }) {
  const [quick, setQuick] = React.useState<QuickReaction[]>([]);
  React.useEffect(() => {
    let current = true;
    void quickReactions().then((reactions) => { if (current) setQuick(reactions); });
    return () => { current = false; };
  }, []);
  return <>
    {quick.map((reaction) => <QuickReactionButton key={"emoji" in reaction ? reaction.emoji : reaction.customEmojiId} reaction={reaction} onReact={onReact} />)}
    <ReactionPicker onPick={onReact}>
      <TriggerButton className="message-action-icon" aria-label="Add reaction">
        <AppIcon icon={appIcons.emojiHappy} size={18} />
      </TriggerButton>
    </ReactionPicker>
  </>;
}

function QuickReactionButton({ reaction, onReact }: { reaction: QuickReaction; onReact(reaction: ReactionEmoji): void }) {
  const custom = useCustomEmoji("customEmojiId" in reaction ? reaction.customEmojiId : null);
  if ("customEmojiId" in reaction && !custom?.url) return null;
  return <button
    type="button"
    className="message-action-icon"
    aria-label={`React with ${"emoji" in reaction ? reaction.emoji : `:${custom?.emoji.name}:`}`}
    onClick={() => onReact(reaction)}
  >
    <ReactionEmojiView emoji={"emoji" in reaction ? reaction.emoji : null} customUrl={custom?.url ?? null} />
  </button>;
}

function ReactionPicker({ onPick, children }: { onPick(reaction: ReactionEmoji): void; children: React.ReactElement }) {
  return <Popover trigger={children} className="icon-picker-panel reaction-picker-panel" placement="bottom end" aria-label="Add reaction">
    {(close) => <EmojiPicker onPick={(picked) => {
      onPick("unicode" in picked ? { emoji: picked.unicode } : { customEmojiId: picked.customId });
      close();
    }} />}
  </Popover>;
}
