import { HtmlPage } from "./HtmlPage";
import { firstGrapheme, truncateGraphemes } from "../pageIcon.mjs";
import ReactMarkdown, { type Components } from "react-markdown";
import remarkGfm from "remark-gfm";
import React from "react";
import { useShallow } from "zustand/react/shallow";
import {
  agentColor,
  formatAgo,
  formatDuration,
  isActive,
  toolTitle,
  useAgentSessionDetail,
  useAgentStore,
  useTick,
  type SessionDetail,
} from "../agentStore";
import { agentService, branchService, errorMessage, type AgentActivity, type AgentSession, type AgentSessionAccess, type AgentSessionShares, type Branch, type FollowUpMode } from "../services";
import { DetailDialog } from "./DetailDialog";
import { AppIcon } from "./AppIcon";
import { MergeView } from "./Branches";
import { appIcons } from "../icons";
import { useAppStore } from "../appStore";

/** Where links in a session go: the full session, or the page it started on. */
export type AgentNavigation = {
  openSession(sessionId: string): void;
  openPage(pageId: string): void;
};

// Small pieces

export function AgentAvatar({ agentId, name, size = 22 }: { agentId: string; name: string | null; size?: number }) {
  const initials = (name ?? "?").split(/\s+/).map((word) => firstGrapheme(word)).slice(0, 2).join("").toUpperCase();
  return (
    <span className="agent-avatar" style={{ "--agent-color": agentColor(agentId), width: size, height: size, fontSize: size * 0.42 } as React.CSSProperties} aria-hidden="true">
      {initials}
    </span>
  );
}

const STATE_LABELS: Record<AgentSession["state"], string> = {
  pending: "Waiting",
  running: "Working",
  waiting: "Needs you",
  idle: "Done",
  failed: "Failed",
};

export function StateBadge({ state, finished = false }: { state: AgentSession["state"]; finished?: boolean }) {
  if (finished) return <span className="agent-state" data-state="finished">Finished</span>;
  return (
    <span className="agent-state" data-state={state}>
      {state === "running" && <span className="agent-spinner" aria-hidden="true" />}
      {STATE_LABELS[state]}
    </span>
  );
}

/** A finished session is out of the lists: they show the others, and the finished on request. */
export function unfinished(sessions: AgentSession[]): AgentSession[] {
  return sessions.filter((session) => !session.finishedAt);
}

function FinishButton({ session }: { session: AgentSession }) {
  const [busy, setBusy] = React.useState(false);
  return (
    <button
      type="button"
      className="agent-button"
      disabled={busy}
      title="Ends the agent's work here and what it may reach through this session. A message reopens it."
      onClick={() => {
        setBusy(true);
        agentService.finish(session.id).catch(() => undefined).finally(() => setBusy(false));
      }}
    >
      Finish
    </button>
  );
}

/** Whether a program acting as the agent is connected now; null when the user can't see the agent. */
function useAgentOnline(agentId: string): boolean | null {
  return useAgentStore((state) => state.agents.find((agent) => agent.id === agentId)?.online ?? null);
}

/** What a session that waits for its agent says: it starts when the agent connects. */
function pendingText(session: AgentSession, online: boolean | null): string {
  const name = session.agentName ?? "The agent";
  return online === false ? `${name} isn't connected. It starts when it connects.` : `Waiting for ${name} to start…`;
}

/** When the agent took the turn's message (`startedAt`), not when it was sent. */
function turnStartedAt(message: AgentActivity): number {
  return new Date(typeof message.data.startedAt === "string" ? message.data.startedAt : message.insertedAt).getTime();
}

const MARKDOWN_PLUGINS = [remarkGfm];

function internalPageId(href: string | undefined): string | null {
  if (!href) return null;
  const match = href.match(/^\/p\/([^/?#]+)/);
  return match ? decodeURIComponent(match[1]) : null;
}

/**
 * An agent's answer as GitHub-flavoured Markdown. Internal `/p/<id>` links open inside n.
 * Memoized: a streamed answer renders the timeline, with every earlier answer, again and again.
 */
export const Markdown = React.memo(function Markdown({ text, onOpenPage }: { text: string; onOpenPage?: (pageId: string) => void }) {
  const components = React.useMemo<Components>(
    () => ({
      a: ({ href, children }) => {
        const pageId = internalPageId(href);
        if (pageId && onOpenPage) {
          return (
            <button
              type="button"
              className="agent-link-button agent-md-page-link"
              onClick={() => onOpenPage(pageId)}
            >
              {children}
            </button>
          );
        }
        return href && /^(https?:|mailto:)/.test(href) ? (
          <a href={href} target="_blank" rel="noreferrer">{children}</a>
        ) : (
          <>{children}</>
        );
      },
      table: ({ children }) => <div className="agent-md-table"><table>{children}</table></div>,
    }),
    [onOpenPage],
  );
  return (
    <div className="agent-md">
      <ReactMarkdown remarkPlugins={MARKDOWN_PLUGINS} components={components}>{text}</ReactMarkdown>
    </div>
  );
});

// The timeline

type Segment =
  | { kind: "user"; activity: AgentActivity }
  | { kind: "message"; activity: AgentActivity }
  | { kind: "plan"; activity: AgentActivity }
  | { kind: "error"; activity: AgentActivity }
  | { kind: "html"; activity: AgentActivity }
  | { kind: "changes"; key: string; targetKey: string; items: AgentActivity[] }
  | { kind: "work"; key: string; items: AgentActivity[] };

type Turn = { turn: number; start: AgentActivity | null; segments: Segment[] };

function changeTargetKey(activity: AgentActivity): string {
  const data = activity.data;
  const target = typeof data.targetPageId === "string" ? data.targetPageId : typeof data.pageId === "string" ? data.pageId : typeof data.tableId === "string" ? data.tableId : activity.id;
  const branch = typeof data.branchId === "string" ? data.branchId : "";
  return `${target}:${branch}`;
}

function turnsOf(activities: AgentActivity[]): Turn[] {
  const turns: Turn[] = [];
  for (const activity of activities) {
    let turn = turns[turns.length - 1];
    if (!turn || turn.turn !== activity.turn) {
      turn = { turn: activity.turn, start: null, segments: [] };
      turns.push(turn);
    }
    if (activity.kind === "user_message" && !turn.start) {
      turn.start = activity;
      turn.segments.push({ kind: "user", activity });
    } else if (activity.kind === "assistant_message") turn.segments.push({ kind: "message", activity });
    else if (activity.kind === "plan") turn.segments.push({ kind: "plan", activity });
    else if (activity.kind === "error") turn.segments.push({ kind: "error", activity });
    else if (activity.kind === "html") turn.segments.push({ kind: "html", activity });
    else if (activity.kind === "change") {
      const targetKey = changeTargetKey(activity);
      const last = turn.segments[turn.segments.length - 1];
      if (last?.kind === "changes" && last.targetKey === targetKey) last.items.push(activity);
      else turn.segments.push({ kind: "changes", key: activity.id, targetKey, items: [activity] });
    } else if (activity.kind === "user_message") turn.segments.push({ kind: "user", activity });
    else {
      const last = turn.segments[turn.segments.length - 1];
      if (last?.kind === "work") last.items.push(activity);
      else turn.segments.push({ kind: "work", key: activity.id, items: [activity] });
    }
  }
  return turns;
}

function SessionTimeline({
  detail,
  onOpenPage,
  canReview,
}: {
  detail: SessionDetail;
  onOpenPage: (pageId: string) => void;
  canReview: boolean;
}) {
  const turns = React.useMemo(() => turnsOf(detail.activities), [detail.activities]);
  const working = isActive(detail.session) || detail.session.state === "waiting";

  // Until the agent takes it, the first message waits in the queue.
  if (turns.length === 0) {
    return (
      <div className="agent-timeline">
        {detail.queue[0] && (
          <div className="agent-user">
            <div className="agent-user-bubble">{String(detail.queue[0].data.text ?? "")}</div>
          </div>
        )}
        {detail.session.state !== "pending" && <div className="agent-empty">Stopped before it started.</div>}
      </div>
    );
  }

  return (
    <div className="agent-timeline">
      {turns.map((turn, turnIndex) => {
        const lastTurn = turnIndex === turns.length - 1;
        const ended = typeof turn.start?.data.endedAt === "string" ? (turn.start.data.endedAt as string) : null;
        const stopReason = turn.start?.data.stopReason as string | undefined;
        return (
          <section className="agent-turn" key={turn.turn}>
            {turn.segments.map((segment, index) => {
              const live = lastTurn && working && index === turn.segments.length - 1;
              switch (segment.kind) {
                case "user":
                  return <UserBubble key={segment.activity.id} activity={segment.activity} />;
                case "message":
                  return (
                    <div key={segment.activity.id} className="agent-message">
                      <Markdown text={String(segment.activity.data.text ?? "")} onOpenPage={onOpenPage} />
                      {segment.activity.status === "running" && <span className="agent-caret" aria-hidden="true" />}
                    </div>
                  );
                case "plan":
                  return <PlanCard key={segment.activity.id} activity={segment.activity} />;
                case "error":
                  return <div key={segment.activity.id} className="agent-error">{String(segment.activity.data.message ?? "Error")}</div>;
                case "html":
                  return (
                    <HtmlPage
                      key={segment.activity.id}
                      sessionId={detail.session.id}
                      activityId={segment.activity.id}
                      title={String(segment.activity.data.title ?? "Page")}
                      height={Number(segment.activity.data.height) || 400}
                    />
                  );
                case "changes":
                  return (
                    <ChangeGroupCard
                      key={segment.key}
                      items={segment.items}
                      session={detail.session}
                      canReview={canReview}
                      onOpenPage={onOpenPage}
                    />
                  );
                case "work":
                  return <WorkGroup key={segment.key} items={segment.items} live={live} />;
              }
            })}
            {ended && turn.start && (
              <div className="agent-turn-end">
                {stopReason === "end_turn" ? "Done" : stopReason === "error" ? "Failed" : "Stopped"} after{" "}
                {formatDuration(new Date(ended).getTime() - turnStartedAt(turn.start))}
              </div>
            )}
          </section>
        );
      })}
    </div>
  );
}

type BlockChangeItem = {
  op?: string;
  type?: string;
  text?: string;
  beforeText?: string;
  afterText?: string;
};

type FieldChangeItem = {
  field?: string;
  before?: string | null;
  after?: string | null;
};

/** Inline card showing what the agent edited (page, branch suggestion, or table) with one-click navigation. */
function ChangeGroupCard({
  items,
  session,
  canReview,
  onOpenPage,
}: {
  items: AgentActivity[];
  session: AgentSession;
  canReview: boolean;
  onOpenPage: (pageId: string) => void;
}) {
  const [expanded, setExpanded] = React.useState(true);
  const [reviewBranch, setReviewBranch] = React.useState<Branch | null>(null);
  const [reviewLoading, setReviewLoading] = React.useState(false);
  const [reviewError, setReviewError] = React.useState<string | null>(null);

  const first = items[0].data;
  const action = String(first.action ?? "");
  const isTable = action === "create_table_row" || action === "update_table_row" || action === "delete_table_row";
  const branchId = typeof first.branchId === "string" ? first.branchId : null;
  const branchPageId = typeof first.branchPageId === "string" ? first.branchPageId : null;
  const sourcePageId = typeof first.pageId === "string" ? first.pageId : null;
  const targetPageId =
    typeof first.targetPageId === "string" ? first.targetPageId : branchPageId ?? sourcePageId ?? (typeof first.tableId === "string" ? first.tableId : null);
  const title = isTable ? String(first.tableName ?? "Table") : String(first.pageTitle ?? "Untitled");

  const blockChanges: BlockChangeItem[] = [];
  let added = 0;
  let updated = 0;
  let deleted = 0;

  for (const act of items) {
    const actItems = Array.isArray(act.data.items) ? (act.data.items as BlockChangeItem[]) : [];
    for (const entry of actItems) {
      blockChanges.push(entry);
      if (entry.op === "add") added += 1;
      else if (entry.op === "delete") deleted += 1;
      else updated += 1;
    }
  }

  const summaryParts: string[] = [];
  if (isTable) {
    const creates = items.filter((a) => a.data.action === "create_table_row").length;
    const updates = items.filter((a) => a.data.action === "update_table_row").length;
    const deletes = items.filter((a) => a.data.action === "delete_table_row").length;
    if (creates > 0) summaryParts.push(`+${creates} row${creates === 1 ? "" : "s"}`);
    if (updates > 0) summaryParts.push(`${updates} updated`);
    if (deletes > 0) summaryParts.push(`-${deletes} deleted`);
  } else {
    if (added > 0) summaryParts.push(`+${added} added`);
    if (updated > 0) summaryParts.push(`${updated} edited`);
    if (deleted > 0) summaryParts.push(`-${deleted} removed`);
  }

  const verb =
    action === "create_page"
      ? "Created page"
      : branchId
        ? "Suggested changes on"
        : isTable
          ? "Updated table"
          : "Edited";

  function openReview() {
    if (!branchId) return;
    if (session.branch && session.branch.id === branchId && session.branch.status === "open") {
      setReviewBranch(session.branch);
      return;
    }
    if (!sourcePageId) return;
    setReviewLoading(true);
    setReviewError(null);
    branchService
      .list(sourcePageId)
      .then((response) => {
        const match = response.branches.find((b) => b.id === branchId);
        if (!match) setReviewError("Branch not found.");
        else if (match.status !== "open") setReviewError(`This branch was already ${match.status}.`);
        else setReviewBranch(match);
      })
      .catch((err) => setReviewError(errorMessage(err)))
      .finally(() => setReviewLoading(false));
  }

  return (
    <div className="agent-change-card" data-branch={branchId ? "true" : undefined}>
      <div className="agent-change-head">
        <button type="button" className="agent-change-toggle" onClick={() => setExpanded((value) => !value)}>
          <span className="agent-change-chevron" aria-hidden="true">{expanded ? "▾" : "▸"}</span>
          <span className="agent-change-label">
            <span>{verb}</span>{" "}
            <strong>{title}</strong>
            {summaryParts.length > 0 && <span className="agent-change-counts"> · {summaryParts.join(", ")}</span>}
          </span>
        </button>
        <div className="agent-change-actions">
          {targetPageId && (
            <button
              type="button"
              className="agent-button agent-change-btn"
              onClick={() => onOpenPage(targetPageId)}
              title={branchId ? "Open the branch beside this chat" : "Open beside this chat"}
            >
              {branchId ? "Open branch" : isTable ? "Open table" : "Open page"}
            </button>
          )}
          {branchId && canReview && (
            <button
              type="button"
              className="agent-button agent-button-primary agent-change-btn"
              disabled={reviewLoading}
              onClick={openReview}
            >
              {reviewLoading ? "Loading…" : "Review"}
            </button>
          )}
        </div>
      </div>
      {reviewError && <div className="agent-change-error">{reviewError}</div>}
      {expanded && (
        <div className="agent-change-body">
          {isTable ? (
            items.map((act) => {
              const rowTitle = String(act.data.rowTitle ?? "Untitled row");
              const rowAction = String(act.data.action ?? "");
              const fields = Array.isArray(act.data.fields) ? (act.data.fields as FieldChangeItem[]) : [];
              return (
                <div key={act.id} className="agent-change-row-item">
                  <div className="agent-change-row-title" data-op={rowAction === "delete_table_row" ? "delete" : rowAction === "create_table_row" ? "add" : "update"}>
                    {rowAction === "create_table_row" ? "+ " : rowAction === "delete_table_row" ? "− " : "~ "}
                    {rowTitle}
                  </div>
                  {fields.length > 0 && (
                    <div className="agent-change-fields">
                      {fields.map((f, idx) => (
                        <span key={idx} className="agent-change-field">
                          <strong>{f.field}:</strong>{" "}
                          {f.before !== undefined && f.before !== null && f.before !== "" ? (
                            <>
                              <span className="agent-change-before">{f.before}</span> →{" "}
                            </>
                          ) : null}
                          <span className="agent-change-after">{f.after ?? "empty"}</span>
                        </span>
                      ))}
                    </div>
                  )}
                </div>
              );
            })
          ) : blockChanges.length > 0 ? (
            <div className="agent-change-diff">
              {blockChanges.slice(0, 12).map((change, idx) => (
                <div key={idx} className="agent-change-diff-item">
                  {(change.op === "update" || change.op === "delete") && change.beforeText !== undefined && (
                    <div className="agent-diff-line" data-kind="remove">
                      <span className="agent-diff-sign">−</span>
                      <span>{change.beforeText || "(empty)"}</span>
                    </div>
                  )}
                  {(change.op === "add" || change.op === "update") && (
                    <div className="agent-diff-line" data-kind="add">
                      <span className="agent-diff-sign">+</span>
                      <span>{change.afterText ?? change.text ?? "(empty)"}</span>
                    </div>
                  )}
                </div>
              ))}
              {blockChanges.length > 12 && (
                <div className="agent-muted">+{blockChanges.length - 12} more changes</div>
              )}
            </div>
          ) : null}
        </div>
      )}
      {reviewBranch && (
        <MergeView action="merge" branch={reviewBranch} onClose={() => setReviewBranch(null)} onDone={() => setReviewBranch(null)} />
      )}
    </div>
  );
}

function UserBubble({ activity }: { activity: AgentActivity }) {
  const author = activity.data.author as { name?: string } | undefined;
  return (
    <div className="agent-user">
      <div className="agent-user-meta">{author?.name ?? "You"} · {formatAgo(activity.insertedAt)}</div>
      <div className="agent-user-bubble">{String(activity.data.text ?? "")}</div>
    </div>
  );
}

function PlanCard({ activity }: { activity: AgentActivity }) {
  const entries = (activity.data.entries as Array<{ content?: string; status?: string }> | undefined) ?? [];
  const done = entries.filter((entry) => entry.status === "completed").length;
  return (
    <div className="agent-plan">
      <div className="agent-plan-head">Plan · {done}/{entries.length}</div>
      <ol>
        {entries.map((entry, index) => (
          <li key={index} data-status={entry.status}>
            <span className="agent-plan-mark" aria-hidden="true">{entry.status === "completed" ? "✓" : entry.status === "in_progress" ? "›" : "○"}</span>
            {entry.content}
          </li>
        ))}
      </ol>
    </div>
  );
}

function WorkGroup({ items, live }: { items: AgentActivity[]; live: boolean }) {
  const [open, setOpen] = React.useState<boolean | null>(null);
  const expanded = open ?? live;
  const running = items.some((item) => item.status === "running" || item.status === "waiting");
  const steps = items.filter((item) => item.kind !== "thought").length;
  const label = running ? "Working" : steps === 0 ? "Thought" : `Worked through ${steps} step${steps === 1 ? "" : "s"}`;
  const shown = expanded ? items : [];

  return (
    <div className="agent-work" data-open={expanded}>
      <button className="agent-work-head" type="button" onClick={() => setOpen(!expanded)}>
        <span className="agent-work-chevron" aria-hidden="true">{expanded ? "▾" : "▸"}</span>
        {running && <span className="agent-spinner" aria-hidden="true" />}
        <span>{label}</span>
        {!expanded && <span className="agent-work-last">{items.length > 0 ? stepTitle(items[items.length - 1]) : ""}</span>}
      </button>
      {shown.length > 0 && (
        <div className="agent-work-items">
          {shown.map((item) => <WorkItem key={item.id} item={item} />)}
        </div>
      )}
    </div>
  );
}

function stepTitle(item: AgentActivity): string {
  if (item.kind === "thought") return "Thinking";
  if (item.kind === "approval") return `Asked: ${toolTitle(item.data.title)}`;
  return toolTitle(item.data.title);
}

function WorkItem({ item }: { item: AgentActivity }) {
  const [open, setOpen] = React.useState(false);

  if (item.kind === "thought") {
    return <div className="agent-step agent-thought">{String(item.data.text ?? "")}</div>;
  }

  if (item.kind === "approval") {
    const options = (item.data.options as Array<{ optionId: string; name: string; kind: string }> | undefined) ?? [];
    const selected = options.find((option) => option.optionId === item.data.selected);
    const answer =
      item.status === "waiting" ? "Waiting for you" :
      item.status === "cancelled" ? "Cancelled" :
      selected ? `${selected.kind.startsWith("allow") ? "Allowed" : "Declined"} by ${String(item.data.answeredBy ?? "someone")}` : "Answered";
    return (
      <div className="agent-step" data-status={item.status}>
        <StepMark status={item.status} />
        <span className="agent-step-title">Asked to {toolTitle(item.data.title)}</span>
        <span className="agent-step-detail">{answer}</span>
      </div>
    );
  }

  const content = (item.data.content as Array<{ type: string; text?: string; path?: string; oldText?: string; newText?: string }> | undefined) ?? [];
  const detail = typeof item.data.input === "string" ? item.data.input : "";
  const output = typeof item.data.output === "string" ? item.data.output : "";
  const hasMore = content.length > 0 || detail !== "" || output !== "";

  return (
    <div className="agent-step-wrap">
      <button className="agent-step" type="button" data-status={item.status} disabled={!hasMore} onClick={() => setOpen(!open)}>
        <StepMark status={item.status} />
        <span className="agent-step-title">{toolTitle(item.data.title)}</span>
        <span className="agent-step-detail">{summary(item)}</span>
      </button>
      {open && (
        <div className="agent-step-body">
          {detail && <pre>{detail}</pre>}
          {content.map((part, index) =>
            part.type === "diff" ? (
              <div key={index} className="agent-diff">
                <div className="agent-diff-path">{part.path}</div>
                {part.oldText ? <pre className="agent-diff-old">{part.oldText}</pre> : null}
                <pre className="agent-diff-new">{part.newText}</pre>
              </div>
            ) : part.text ? (
              <pre key={index}>{part.text}</pre>
            ) : null,
          )}
          {content.length === 0 && output && <pre>{output}</pre>}
        </div>
      )}
    </div>
  );
}

function summary(item: AgentActivity): string {
  const locations = item.data.locations as Array<{ path?: string }> | undefined;
  if (locations?.[0]?.path) return locations[0].path;
  const input = typeof item.data.input === "string" ? item.data.input : "";
  try {
    const parsed = JSON.parse(input) as Record<string, unknown>;
    const first = Object.values(parsed).find((value) => typeof value === "string") as string | undefined;
    return first ? truncateGraphemes(first, 80) : "";
  } catch {
    return truncateGraphemes(input, 80);
  }
}

function StepMark({ status }: { status: string }) {
  if (status === "running" || status === "waiting") return <span className="agent-spinner" aria-hidden="true" />;
  return <span className="agent-step-mark" data-status={status} aria-hidden="true">{status === "failed" ? "×" : status === "cancelled" ? "–" : "✓"}</span>;
}

// Approvals

function ApprovalPanel({ session, approval, compact = false, canAnswer = true }: { session: AgentSession; approval: AgentActivity; compact?: boolean; canAnswer?: boolean }) {
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const options = (approval.data.options as Array<{ optionId: string; name: string; kind: string }> | undefined) ?? [];
  const input = typeof approval.data.input === "string" ? approval.data.input : "";
  const content = (approval.data.content as Array<{ type: string; text?: string; path?: string; newText?: string }> | undefined) ?? [];
  const access = approval.data.access as { pageId: string; title: string } | undefined;
  const answerer = approvalAnswerer(session, approval);
  const agentName = session.agentName ?? "The agent";

  async function answer(optionId: string) {
    setBusy(true);
    setError(null);
    try {
      await agentService.respond(session.id, approval.id, optionId);
    } catch (err) {
      setError(errorMessage(err));
      setBusy(false);
    }
  }

  return (
    <div className="agent-approval" data-compact={compact}>
      {access ? (
        <div className="agent-approval-title">
          Let <strong>{agentName}</strong> read <strong>{access.title || "Untitled"}</strong> in this session?
        </div>
      ) : (
        <div className="agent-approval-title">
          <strong>{agentName}</strong> wants to {toolTitle(approval.data.title)}
        </div>
      )}
      {access && !compact && approval.data.shared === true && (
        <div className="agent-muted">Everyone who sees this session will see what {agentName} reads from it.</div>
      )}
      {!compact && input && <pre className="agent-approval-input">{input}</pre>}
      {!compact && content.map((part, index) => part.type === "diff" ? <pre key={index} className="agent-diff-new">{part.newText}</pre> : null)}
      {error && <div className="error">{error}</div>}
      {!canAnswer && <div className="agent-muted">{answerer ? `${answerer.name} answers this: ${agentName} works for them.` : `${session.startedBy?.name ?? "The owner"} or someone the session is fully shared with answers this.`}</div>}
      <div className="agent-approval-actions" hidden={!canAnswer}>
        {options.map((option) => (
          <button
            key={option.optionId}
            type="button"
            className={option.kind === "allow_once" ? "agent-button agent-button-primary" : "agent-button"}
            disabled={busy}
            onClick={() => void answer(option.optionId)}
          >
            {option.kind === "allow_always" ? "Always allow" : option.kind === "reject_once" ? "Decline" : option.kind === "reject_always" ? "Always decline" : option.name}
          </button>
        ))}
      </div>
    </div>
  );
}

// The dock: status, queue, approval or composer

/** What each access lets the user do (`Backend.Agents.session_access/2`). */
const mayAnswer = (access: AgentSessionAccess) => access === "owner" || access === "full";

/** Who answers an approval: whom it asks, else the turn's person (`Backend.Agents.respond/4`). */
function approvalAnswerer(session: AgentSession, approval: AgentActivity): { id: string; name: string } | null {
  return (approval.data.for as { id: string; name: string } | undefined) ?? session.turnBy;
}

function mayAnswerApproval(session: AgentSession, approval: AgentActivity, access: AgentSessionAccess, userId: string | null | undefined): boolean {
  const answerer = approvalAnswerer(session, approval);
  return answerer ? answerer.id === userId : mayAnswer(access);
}
const maySend = (access: AgentSessionAccess) => access !== "view";

function SessionDock({ detail }: { detail: SessionDetail }) {
  const { session, access } = detail;
  const [text, setText] = React.useState("");
  const [mode, setMode] = React.useState<FollowUpMode>("queue");
  const [error, setError] = React.useState<string | null>(null);
  const working = isActive(session);
  const online = useAgentOnline(session.agentId);
  const now = useTick(working);
  const approval = [...detail.activities].reverse().find((activity) => activity.kind === "approval" && activity.status === "waiting");
  const turnStart = [...detail.activities].reverse().find((activity) => activity.kind === "user_message" && !activity.data.endedAt);
  const queued = detail.activities.length === 0 ? detail.queue.slice(1) : detail.queue;
  const userId = useAppStore((state) => state.auth.activeWorkspaceUserId);
  const mayRemove = (message: AgentActivity) =>
    mayAnswer(access) || (message.data.author as { id?: string } | undefined)?.id === userId;

  async function send() {
    const message = text.trim();
    if (!message) return;
    setError(null);
    setText("");
    try {
      await agentService.send(session.id, message, working ? mode : "queue");
    } catch (err) {
      setText(message);
      setError(errorMessage(err));
    }
  }

  async function stop() {
    try {
      await agentService.stop(session.id);
    } catch (err) {
      setError(errorMessage(err));
    }
  }

  return (
    <div className="agent-dock">
      {(working || session.state === "waiting") && (
        <div className="agent-status-line">
          {session.state === "running" && online !== false && <span className="agent-spinner" aria-hidden="true" />}
          <span>
            {session.state === "pending"
              ? pendingText(session, online)
              : online === false
                ? `${session.agentName ?? "The agent"} isn't connected`
                : session.state === "waiting" ? (approval && mayAnswerApproval(session, approval, access, userId) ? "Waiting for your answer" : "Waiting for an answer") : "Working"}
            {turnStart && session.state !== "pending" && online !== false ? ` for ${formatDuration(now - turnStartedAt(turnStart))}` : ""}
          </span>
          {mayAnswer(access) && <button type="button" className="agent-link-button" onClick={() => void stop()}>Stop</button>}
        </div>
      )}
      {queued.length > 0 && (
        <div className="agent-queue">
          {queued.map((item) => item.status === "held" ? (
            <HeldMessage key={item.id} session={session} message={item} canReview={access === "owner"} canRemove={mayRemove(item)} />
          ) : (
            <div key={item.id} className="agent-queue-item">
              <span>Queued</span>
              <span className="agent-queue-text">{String(item.data.text ?? "")}</span>
              {mayRemove(item) && <RemoveMessage session={session} message={item} />}
            </div>
          ))}
        </div>
      )}
      {online === false && !working && session.state !== "waiting" && queued.some((item) => item.status === "pending") && (
        <div className="agent-notice">{session.agentName ?? "The agent"} isn't connected. It gets your messages when it connects.</div>
      )}
      {session.finishedAt && (
        <div className="agent-notice">
          Finished{session.finishedBy ? ` by ${session.finishedBy.name}` : ""} {formatAgo(session.finishedAt)}. A message reopens it.
        </div>
      )}
      {session.state === "failed" && !session.finishedAt && <div className="agent-notice">The turn failed. Send a message to try again.</div>}
      {error && <div className="error">{error}</div>}
      {approval ? (
        <ApprovalPanel session={session} approval={approval} canAnswer={mayAnswerApproval(session, approval, access, userId)} />
      ) : !maySend(access) ? (
        <div className="agent-notice">You can read this session.</div>
      ) : (
        <form
          className="agent-composer"
          onSubmit={(event) => {
            event.preventDefault();
            void send();
          }}
        >
          <textarea
            value={text}
            rows={2}
            placeholder={
              access === "interact"
                ? `${session.startedBy?.name ?? "The owner"} approves your messages before ${session.agentName ?? "the agent"} gets them`
                : working ? `Tell ${session.agentName ?? "the agent"} something while it works…` : `Reply to ${session.agentName ?? "the agent"}…`
            }
            onChange={(event) => setText(event.currentTarget.value)}
            onKeyDown={(event) => {
              if (event.key === "Enter" && !event.shiftKey && !event.nativeEvent.isComposing) {
                event.preventDefault();
                void send();
              }
            }}
          />
          <div className="agent-composer-actions">
            {working && (
              <div className="agent-mode" role="radiogroup" aria-label="While the agent works">
                <button type="button" role="radio" aria-checked={mode === "steer"} onClick={() => setMode("steer")} title="Stop the current step and handle this now">Steer</button>
                <button type="button" role="radio" aria-checked={mode === "queue"} onClick={() => setMode("queue")} title="Send this when the agent is done">Queue</button>
              </div>
            )}
            <button type="submit" className="agent-button agent-button-primary" disabled={!text.trim()}>Send</button>
          </div>
        </form>
      )}
    </div>
  );
}

/** A message waiting for the owner: they let it go to the agent or cancel it. */
/** Takes a message back before the agent gets it. */
function RemoveMessage({ session, message }: { session: AgentSession; message: AgentActivity }) {
  const [error, setError] = React.useState<string | null>(null);
  return (
    <>
      <button
        type="button"
        className="agent-link-button agent-queue-remove"
        onClick={() => agentService.removeMessage(session.id, message.id).catch((err) => setError(errorMessage(err)))}
      >
        Remove
      </button>
      {error && <div className="error">{error}</div>}
    </>
  );
}

function HeldMessage({ session, message, canReview, canRemove }: { session: AgentSession; message: AgentActivity; canReview: boolean; canRemove: boolean }) {
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const author = (message.data.author as { name?: string } | undefined)?.name ?? "Someone";

  function review(approve: boolean) {
    setBusy(true);
    setError(null);
    agentService.review(session.id, message.id, approve).catch((err) => {
      setError(errorMessage(err));
      setBusy(false);
    });
  }

  return (
    <div className="agent-queue-item" data-held="true">
      <span>{canReview ? `From ${author}` : `Waiting for ${session.startedBy?.name ?? "the owner"}`}</span>
      <span className="agent-queue-text">{String(message.data.text ?? "")}</span>
      {!canReview && canRemove && <RemoveMessage session={session} message={message} />}
      {canReview && (
        <span className="agent-held-actions">
          <button type="button" className="agent-button agent-button-primary" disabled={busy} onClick={() => review(true)}>Send to {session.agentName ?? "the agent"}</button>
          <button type="button" className="agent-button" disabled={busy} onClick={() => review(false)}>Decline</button>
        </span>
      )}
      {error && <div className="error">{error}</div>}
    </div>
  );
}

const LEVELS = [
  { id: "view", label: "Can view" },
  { id: "interact", label: "Can interact, you approve" },
  { id: "full", label: "Full access" },
] as const;

/** Whom the session is shared with; its owner changes it. */
/**
 * Who sees a session: for `team`, everyone with access to the agent (who all work in it), or on a
 * page, everyone who can see the page (who can edit it works in it).
 */
export function visibilityLabel(agentName: string | null, visibility: AgentSession["visibility"], owner?: string, pageTitle?: string | null) {
  if (visibility === "team") return pageTitle !== undefined ? `Everyone who can see ${pageTitle || "this page"}` : `Everyone with access to ${agentName ?? "the agent"}`;
  return owner ? `Only ${owner} and people it's shared with` : "Only me";
}

function ShareSessionDialog({ session, onClose }: { session: AgentSession; onClose(): void }) {
  const [shares, setShares] = React.useState<AgentSessionShares | null>(null);
  const [error, setError] = React.useState<string | null>(null);
  const [busy, setBusy] = React.useState(false);
  const [principal, setPrincipal] = React.useState("");
  const [level, setLevel] = React.useState<(typeof LEVELS)[number]["id"]>("view");

  React.useEffect(() => {
    agentService.shares(session.id).then(setShares).catch((err) => setError(errorMessage(err)));
  }, [session.id]);

  function run(action: Promise<AgentSessionShares>) {
    setBusy(true);
    setError(null);
    action
      .then(setShares)
      .catch((err) => setError(errorMessage(err)))
      .finally(() => setBusy(false));
  }

  const shared = new Set(shares?.shares.map((share) => `${share.principalType}:${share.principalId}`));
  const choices = [
    ...(shares?.members ?? []).map((member) => ({ key: `user:${member.id}`, label: member.name })),
    ...(shares?.groups ?? []).map((group) => ({ key: `group:${group.id}`, label: `${group.name} (group)` })),
  ].filter((choice) => !shared.has(choice.key));

  function share(key: string, shareLevel: (typeof LEVELS)[number]["id"]) {
    const [principalType, principalId] = key.split(":") as ["user" | "group", string];
    run(agentService.share(session.id, { principalType, principalId, level: shareLevel }));
  }

  return (
    <DetailDialog title="Share session" onClose={onClose}>
      <div className="settings-detail-section agent-share-who">
        <label>
          <span>Who sees it</span>
          <select
            value={session.visibility}
            disabled={busy || !shares?.canShare}
            onChange={(event) => run(agentService.setVisibility(session.id, event.currentTarget.value as AgentSession["visibility"]))}
          >
            <option value="team">{visibilityLabel(session.agentName, "team", undefined, session.pageId ? session.pageTitle : undefined)}</option>
            <option value="private">{visibilityLabel(session.agentName, "private", session.startedBy?.name)}</option>
          </select>
        </label>
      </div>
      {error && <div className="settings-error">{error}</div>}
      {!shares && !error && <div className="agent-muted">Loading…</div>}
      {shares && (
        <div className="settings-detail-section agent-share-list">
          {shares.shares.length === 0 && <div className="agent-muted">Not shared with anyone.</div>}
          {shares.shares.map((item) => (
            <div key={item.id} className="agent-project-row">
              <strong>{item.name ?? "Removed"}{item.principalType === "group" ? " (group)" : ""}</strong>
              {shares.canShare ? (
                <select value={item.level} disabled={busy} onChange={(event) => share(`${item.principalType}:${item.principalId}`, event.currentTarget.value as (typeof LEVELS)[number]["id"])}>
                  {LEVELS.map((option) => <option key={option.id} value={option.id}>{option.label}</option>)}
                </select>
              ) : (
                <span className="agent-muted">
                  {item.level === "interact" ? `Can interact, ${session.startedBy?.name ?? "the owner"} approves` : LEVELS.find((option) => option.id === item.level)?.label}
                </span>
              )}
              {shares.canShare && (
                <button type="button" className="agent-link-button" disabled={busy} onClick={() => run(agentService.unshare(session.id, item.id))}>Remove</button>
              )}
            </div>
          ))}
          {shares.canShare && choices.length > 0 && (
            <form
              className="agent-share-add"
              onSubmit={(event) => {
                event.preventDefault();
                const key = principal || choices[0]?.key;
                if (key) share(key, level);
                setPrincipal("");
              }}
            >
              <select value={principal || choices[0]?.key} onChange={(event) => setPrincipal(event.currentTarget.value)}>
                {choices.map((choice) => <option key={choice.key} value={choice.key}>{choice.label}</option>)}
              </select>
              <select value={level} onChange={(event) => setLevel(event.currentTarget.value as (typeof LEVELS)[number]["id"])}>
                {LEVELS.map((option) => <option key={option.id} value={option.id}>{option.label}</option>)}
              </select>
              <button type="submit" className="agent-button agent-button-primary" disabled={busy}>Share</button>
            </form>
          )}
        </div>
      )}
    </DetailDialog>
  );
}

// The full session

/** A session: on its own screen, or in the persistent agent sidebar (`onBack` returns to the conversation list). */
export function AgentSessionView({
  sessionId,
  navigation,
  onBack,
  onClose,
}: {
  sessionId: string;
  navigation: AgentNavigation;
  onBack?: () => void;
  onClose?: () => void;
}) {
  const found = useAgentSessionDetail(sessionId);
  const detail = found === "missing" ? null : found;
  const scrollRef = React.useRef<HTMLDivElement>(null);
  const stick = React.useRef(true);
  const lastActivity = detail?.activities[detail.activities.length - 1];
  const [sharing, setSharing] = React.useState(false);
  const online = useAgentOnline(detail?.session.agentId ?? "");

  React.useLayoutEffect(() => {
    const element = scrollRef.current;
    if (element && stick.current) element.scrollTop = element.scrollHeight;
  }, [detail?.activities.length, lastActivity?.updatedAt, lastActivity?.data.text]);

  const openPageKeepingChat = React.useCallback(
    (pageId: string) => {
      // Keep this exact conversation pinned in the Agent Sidebar while inspecting the page/branch.
      useAgentStore.getState().openSessionPanel(sessionId);
      navigation.openPage(pageId);
    },
    [sessionId, navigation],
  );

  if (found === "missing") return <div className="agents-state">This session doesn't exist.</div>;
  if (!detail) return <div className="agents-state">Loading session…</div>;
  const { session } = detail;

  return (
    <div className="agent-session" data-variant={onBack ? "panel" : "screen"}>
      <header className="agent-session-head">
        {onBack && (
          <button type="button" className="agent-icon-button" aria-label="All conversations" title="All conversations" onClick={onBack}>
            <AppIcon icon={appIcons.chevronLeft} size={16} />
          </button>
        )}
        <AgentAvatar agentId={session.agentId} name={session.agentName} size={20} />
        <div className="agent-session-heading">
          <h1>{session.title || "Untitled session"}</h1>
          <div className="agent-session-meta">
            {session.agentName}
            {online !== null && <span className="agent-online" data-online={online} title={online ? "Connected" : "Not connected"} aria-label={online ? "Connected" : "Not connected"} />}
            {session.startedBy && <> · started by {session.startedBy.name}</>}
            {session.pageId && (
              <>
                {" "}
                · on{" "}
                <button type="button" className="agent-link-button" onClick={() => openPageKeepingChat(session.pageId!)}>
                  {session.pageTitle || "Untitled"}
                </button>
              </>
            )}
          </div>
        </div>
        <StateBadge state={session.state} finished={!!session.finishedAt} />
        {mayAnswer(detail.access) && !session.finishedAt && <FinishButton session={session} />}
        {onBack ? (
          <>
            <button type="button" className="agent-icon-button" aria-label="Open full screen" title="Open full screen" onClick={() => navigation.openSession(session.id)}>
              <AppIcon icon={appIcons.externalLink} size={15} />
            </button>
            {onClose && (
              <button type="button" className="agent-icon-button" aria-label="Close sidebar" title="Close sidebar" onClick={onClose}>
                <AppIcon icon={appIcons.close} size={16} />
              </button>
            )}
          </>
        ) : (
          <button type="button" className="agent-button" onClick={() => setSharing(true)}>Share</button>
        )}
      </header>
      <SuggestionBar session={session} canReview={mayAnswer(detail.access)} onOpenPage={openPageKeepingChat} />
      <TouchedBar detail={detail} canReview={mayAnswer(detail.access)} onOpenPage={openPageKeepingChat} />
      {sharing && <ShareSessionDialog session={session} onClose={() => setSharing(false)} />}
      <div
        className="agent-session-scroll"
        ref={scrollRef}
        onScroll={(event) => {
          const element = event.currentTarget;
          stick.current = element.scrollHeight - element.scrollTop - element.clientHeight < 40;
        }}
      >
        <SessionTimeline detail={detail} onOpenPage={openPageKeepingChat} canReview={mayAnswer(detail.access)} />
      </div>
      <SessionDock detail={detail} />
    </div>
  );
}

// Suggestions

/**
 * A suggesting session's branch: its changes reviewed in the merge view and merged into the page,
 * or discarded. Each message after that gets a new branch.
 */
function SuggestionBar({ session, canReview, onOpenPage }: { session: AgentSession; canReview: boolean; onOpenPage: (pageId: string) => void }) {
  const [reviewing, setReviewing] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const branch = session.branch;
  if (session.mode !== "suggest" || !branch) return null;
  if (branch.status === "open" && !session.suggested) return null;

  if (branch.status !== "open") {
    return <div className="agent-suggestion" data-status={branch.status}>{branch.status === "merged" ? "Suggestions merged into the page." : "Suggestions discarded."}</div>;
  }

  return (
    <div className="agent-suggestion" data-status="open">
      <span className="agent-suggestion-text">
        {session.agentName ?? "The agent"} suggests changes on{" "}
        <button type="button" className="agent-link-button" onClick={() => onOpenPage(branch.branchPageId)}>a branch copy</button>.
      </span>
      {error && <span className="error">{error}</span>}
      {canReview && (
        <span className="agent-suggestion-actions">
          <button
            type="button"
            className="agent-button"
            onClick={() => {
              if (!window.confirm("Discard the suggested changes?")) return;
              setError(null);
              branchService.close(branch.id).catch((err) => setError(errorMessage(err)));
            }}
          >
            Discard
          </button>
          <button type="button" className="agent-button agent-button-primary" onClick={() => setReviewing(true)}>Review changes</button>
        </span>
      )}
      {reviewing && <MergeView action="merge" branch={branch} onClose={() => setReviewing(false)} onDone={() => setReviewing(false)} />}
    </div>
  );
}

type TouchedTarget = {
  key: string;
  kind: "branch" | "new_page" | "page" | "table";
  title: string;
  targetPageId: string;
  sourcePageId: string | null;
  branchId: string | null;
  branchName: string | null;
  added: number;
  updated: number;
  deleted: number;
};

function touchedTargetsOf(detail: SessionDetail): TouchedTarget[] {
  const byKey = new Map<string, TouchedTarget>();

  for (const activity of detail.activities) {
    if (activity.kind !== "change") continue;
    const data = activity.data;
    const action = String(data.action ?? "");
    const isTable = action === "create_table_row" || action === "update_table_row" || action === "delete_table_row";
    const branchId = typeof data.branchId === "string" ? data.branchId : null;
    const branchPageId = typeof data.branchPageId === "string" ? data.branchPageId : null;
    const sourcePageId = typeof data.pageId === "string" ? data.pageId : null;
    const targetPageId =
      typeof data.targetPageId === "string"
        ? data.targetPageId
        : branchPageId ?? sourcePageId ?? (typeof data.tableId === "string" ? data.tableId : null);
    if (!targetPageId) continue;

    const key = branchId ? `branch:${branchId}` : `${isTable ? "table" : "page"}:${targetPageId}`;
    const existing = byKey.get(key);
    const kind: TouchedTarget["kind"] = branchId
      ? "branch"
      : isTable
        ? "table"
        : action === "create_page"
          ? "new_page"
          : "page";
    const title = isTable ? String(data.tableName ?? "Table") : String(data.pageTitle ?? "Untitled");
    const branchName = typeof data.branchName === "string" ? data.branchName : null;

    let added = 0;
    let updated = 0;
    let deleted = 0;
    if (isTable) {
      if (action === "create_table_row") added = 1;
      else if (action === "delete_table_row") deleted = 1;
      else updated = 1;
    } else if (Array.isArray(data.items)) {
      for (const item of data.items as BlockChangeItem[]) {
        if (item.op === "add") added += 1;
        else if (item.op === "delete") deleted += 1;
        else updated += 1;
      }
    }

    if (existing) {
      existing.added += added;
      existing.updated += updated;
      existing.deleted += deleted;
      if (title && title !== "Untitled") existing.title = title;
    } else {
      byKey.set(key, {
        key,
        kind,
        title,
        targetPageId,
        sourcePageId,
        branchId,
        branchName,
        added,
        updated,
        deleted,
      });
    }
  }

  // Also include a suggest-mode session's active branch even if edits predated change activities.
  const branch = detail.session.branch;
  if (branch && detail.session.suggested) {
    const key = `branch:${branch.id}`;
    if (!byKey.has(key)) {
      byKey.set(key, {
        key,
        kind: "branch",
        title: detail.session.pageTitle || branch.name || "Untitled",
        targetPageId: branch.branchPageId,
        sourcePageId: branch.pageId,
        branchId: branch.id,
        branchName: branch.name,
        added: 0,
        updated: 0,
        deleted: 0,
      });
    }
  }

  return [...byKey.values()];
}

function touchedSummary(item: TouchedTarget): string {
  const parts: string[] = [];
  if (item.kind === "table") {
    if (item.added > 0) parts.push(`+${item.added} row${item.added === 1 ? "" : "s"}`);
    if (item.updated > 0) parts.push(`${item.updated} updated`);
    if (item.deleted > 0) parts.push(`-${item.deleted} deleted`);
  } else {
    if (item.added > 0) parts.push(`+${item.added}`);
    if (item.updated > 0) parts.push(`${item.updated} edited`);
    if (item.deleted > 0) parts.push(`-${item.deleted}`);
  }
  return parts.join(", ");
}

function touchedKindLabel(kind: TouchedTarget["kind"]): string {
  switch (kind) {
    case "branch":
      return "Branch";
    case "new_page":
      return "New page";
    case "table":
      return "Table";
    default:
      return "Page";
  }
}

/**
 * Pinned summary of every page, branch, and table this session has touched, right below the
 * session header so it never scrolls out of sight in long conversations.
 */
function TouchedBar({
  detail,
  canReview,
  onOpenPage,
}: {
  detail: SessionDetail;
  canReview: boolean;
  onOpenPage: (pageId: string) => void;
}) {
  const items = React.useMemo(() => touchedTargetsOf(detail), [detail]);
  const [expanded, setExpanded] = React.useState(false);
  const [reviewBranch, setReviewBranch] = React.useState<Branch | null>(null);
  const [loadingBranchId, setLoadingBranchId] = React.useState<string | null>(null);
  const [error, setError] = React.useState<string | null>(null);

  if (items.length === 0) return null;

  function openReview(item: TouchedTarget) {
    if (!item.branchId) return;
    if (detail.session.branch && detail.session.branch.id === item.branchId && detail.session.branch.status === "open") {
      setReviewBranch(detail.session.branch);
      return;
    }
    if (!item.sourcePageId) return;
    setLoadingBranchId(item.branchId);
    setError(null);
    branchService
      .list(item.sourcePageId)
      .then((response) => {
        const match = response.branches.find((b) => b.id === item.branchId);
        if (!match) setError("Branch not found.");
        else if (match.status !== "open") setError(`Branch "${item.title}" was already ${match.status}.`);
        else setReviewBranch(match);
      })
      .catch((err) => setError(errorMessage(err)))
      .finally(() => setLoadingBranchId(null));
  }

  return (
    <div className="agent-touched-bar" data-open={expanded}>
      <div className="agent-touched-summary">
        <button
          type="button"
          className="agent-touched-toggle"
          aria-expanded={expanded}
          onClick={() => setExpanded((value) => !value)}
        >
          <span className="agent-change-chevron" aria-hidden="true">{expanded ? "▾" : "▸"}</span>
          <span>Changed ({items.length})</span>
        </button>
        {!expanded && (
          <div className="agent-touched-chips">
            {items.slice(0, 3).map((item) => (
              <button
                key={item.key}
                type="button"
                className="agent-touched-chip"
                data-kind={item.kind}
                title={`Open ${touchedKindLabel(item.kind).toLowerCase()}: ${item.title}`}
                onClick={() => onOpenPage(item.targetPageId)}
              >
                <span className="agent-touched-chip-kind">{touchedKindLabel(item.kind)}</span>
                <span className="agent-touched-chip-title">{item.title}</span>
              </button>
            ))}
            {items.length > 3 && (
              <button type="button" className="agent-link-button agent-touched-more" onClick={() => setExpanded(true)}>
                +{items.length - 3} more
              </button>
            )}
          </div>
        )}
      </div>
      {error && <div className="agent-change-error">{error}</div>}
      {expanded && (
        <div className="agent-touched-list">
          {items.map((item) => {
            const counts = touchedSummary(item);
            return (
              <div key={item.key} className="agent-touched-row">
                <button
                  type="button"
                  className="agent-touched-row-link"
                  onClick={() => onOpenPage(item.targetPageId)}
                >
                  <span className="agent-touched-badge" data-kind={item.kind}>{touchedKindLabel(item.kind)}</span>
                  <span className="agent-touched-row-title">{item.title}</span>
                  {counts && <span className="agent-change-counts">{counts}</span>}
                </button>
                <div className="agent-change-actions">
                  <button
                    type="button"
                    className="agent-button agent-change-btn"
                    onClick={() => onOpenPage(item.targetPageId)}
                  >
                    Open
                  </button>
                  {item.branchId && canReview && (
                    <button
                      type="button"
                      className="agent-button agent-button-primary agent-change-btn"
                      disabled={loadingBranchId === item.branchId}
                      onClick={() => openReview(item)}
                    >
                      {loadingBranchId === item.branchId ? "…" : "Review"}
                    </button>
                  )}
                </div>
              </div>
            );
          })}
        </div>
      )}
      {reviewBranch && (
        <MergeView action="merge" branch={reviewBranch} onClose={() => setReviewBranch(null)} onDone={() => setReviewBranch(null)} />
      )}
    </div>
  );
}
