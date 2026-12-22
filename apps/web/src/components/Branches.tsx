import React from "react";
import type { TextSpan } from "protocol-js";
import { useAppStore } from "../appStore";
import { appIcons } from "../icons";
import {
  branchService,
  historyService,
  type Branch,
  type BranchChange,
  type BranchConflict,
  type BranchPreview,
  type ConflictChoice,
  type HistoryBlock,
} from "../services";
import { spanDiff } from "../wordDiff.mjs";
import { AppIcon } from "./AppIcon";
import { PageLink } from "./PageLink";
import { BlockMarker, relativeTime, withDepth, type PreviewBlock } from "./PageHistory";
import { TextSpans } from "./RichText";
import { Modal, Popover, TriggerButton } from "./overlays";

/**
 * The page's open branches, and the branch the page is a copy of, if it is one. Reloaded when the
 * server says they changed, and once back online, since that wasn't heard meanwhile.
 */
export function useBranches(pageId: string, enabled: boolean) {
  const [branches, setBranches] = React.useState<Branch[]>([]);
  const [branch, setBranch] = React.useState<Branch | null>(null);
  const online = useAppStore((state) => state.sync.connection === "online");

  const reload = React.useCallback(async () => {
    if (!enabled) return;
    const result = await branchService.list(pageId);
    setBranches(result.branches);
    setBranch(result.branch);
  }, [enabled, pageId]);

  React.useEffect(() => {
    setBranches([]);
    setBranch(null);
    void reload().catch(() => undefined);
  }, [reload]);

  const wasOnline = React.useRef(online);
  React.useEffect(() => {
    if (online && !wasOnline.current) void reload().catch(() => undefined);
    wasOnline.current = online;
  }, [online, reload]);

  React.useEffect(() => {
    function changed(event: Event) {
      if ((event as CustomEvent<{ pageId: string }>).detail.pageId === pageId) void reload().catch(() => undefined);
    }
    window.addEventListener("branches_changed", changed);
    return () => window.removeEventListener("branches_changed", changed);
  }, [pageId, reload]);

  return { branches, branch, reload };
}

/** The top bar's branch button: the page's open branches, and creating one. */
export function BranchMenu({
  branches,
  canCreate,
  pageId,
  onNavigatePage,
}: {
  branches: Branch[];
  canCreate: boolean;
  pageId: string;
  onNavigatePage: (pageId: string) => void;
}) {
  const [open, setOpen] = React.useState(false);
  const [name, setName] = React.useState("");
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  async function create(event: React.FormEvent) {
    event.preventDefault();
    setPending(true);
    setError(null);
    try {
      const branch = await branchService.create(pageId, name);
      setName("");
      setOpen(false);
      onNavigatePage(branch.branchPageId);
    } catch (reason) {
      setError(message(reason));
    } finally {
      setPending(false);
    }
  }

  return (
    <div className="branch-menu">
      <Popover
        className="branch-popover"
        placement="bottom end"
        aria-label="Branches"
        isOpen={open}
        onOpenChange={setOpen}
        trigger={
          <TriggerButton className="page-actions-button" aria-label="Branches">
            <AppIcon icon={appIcons.gitBranch} size={18} />
            {branches.length > 0 && <span className="branch-count">{branches.length}</span>}
          </TriggerButton>
        }
      >
          <div className="branch-popover-title">Branches</div>
          {branches.length === 0 && <p className="branch-empty">No open branches. A branch is a copy of this page you can edit and merge back.</p>}
          {branches.map((branch) => (
            <PageLink
              key={branch.id}
              className="branch-item"
              pageId={branch.branchPageId}
              onNavigate={(pageId) => {
                setOpen(false);
                onNavigatePage(pageId);
              }}
            >
              <AppIcon icon={appIcons.gitBranch} size={16} />
              <span className="branch-item-main">
                <span className="branch-item-name">{branch.name}</span>
                <span className="branch-item-meta">
                  {branch.createdBy?.name ?? "Someone"} · {relativeTime(branch.insertedAt)}
                </span>
              </span>
            </PageLink>
          ))}
          {canCreate && (
            <form className="branch-create" onSubmit={(event) => void create(event)}>
              <input
                aria-label="Branch name"
                placeholder="New branch name"
                value={name}
                onChange={(event) => setName(event.currentTarget.value)}
              />
              <button type="submit" disabled={pending}>
                {pending ? "Creating…" : "Create"}
              </button>
            </form>
          )}
          {error && <p className="branch-error">{error}</p>}
      </Popover>
    </div>
  );
}

export function BranchBanner({
  branch,
  canEdit,
  onChanged,
  onNavigatePage,
}: {
  branch: Branch;
  canEdit: boolean;
  /** After the branch page changed (updated from main), so it syncs. */
  onChanged: () => void;
  onNavigatePage: (pageId: string) => void;
}) {
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [reviewing, setReviewing] = React.useState<"merge" | "update" | null>(null);

  async function remove() {
    if (!window.confirm(`Delete "${branch.name}"? Its changes are lost.`)) return;
    setPending(true);
    setError(null);
    try {
      await branchService.close(branch.id);
      onNavigatePage(branch.pageId);
    } catch (reason) {
      setError(message(reason));
      setPending(false);
    }
  }

  const open = branch.status === "open";

  return (
    <>
      <div className="branch-banner" role="status">
        <AppIcon icon={appIcons.gitBranch} size={16} />
        <span className="branch-banner-text">
          <strong>{branch.name}</strong>
          {" is a branch of "}
          <PageLink className="branch-banner-link" pageId={branch.pageId} onNavigate={onNavigatePage}>
            {branch.pageTitle || "Untitled"}
          </PageLink>
          {!open && <span className="branch-banner-status">{branch.status === "merged" ? " · merged" : " · deleted"}</span>}
        </span>
        {error && <span className="branch-error">{error}</span>}
        {open && canEdit && (
          <span className="branch-banner-actions">
            <button type="button" disabled={pending} onClick={() => setReviewing("update")}>
              Update from original
            </button>
            <button className="danger" type="button" disabled={pending} onClick={() => void remove()}>
              <AppIcon icon={appIcons.trash} size={15} />
              Delete branch
            </button>
            <button className="primary" type="button" disabled={pending} onClick={() => setReviewing("merge")}>
              <AppIcon icon={appIcons.gitMerge} size={15} />
              Merge into original
            </button>
          </span>
        )}
      </div>
      {reviewing && (
        <MergeView
          action={reviewing}
          branch={branch}
          onClose={() => setReviewing(null)}
          onDone={() => {
            setReviewing(null);
            if (reviewing === "merge") onNavigatePage(branch.pageId);
            else onChanged();
          }}
        />
      )}
    </>
  );
}

type Choice = { choice: "main" } | { choice: "branch" } | { choice: "both" } | { choice: "edit"; text: string };

const keyOf = (conflict: BranchConflict) => `${conflict.blockId}|${conflict.field}`;

/** A line of the diff: a block as it reads after (a deleted one as it was), its change and conflicts. */
type Row = {
  id: string;
  block: PreviewBlock | null;
  change: BranchChange | null;
  conflicts: BranchConflict[];
};

type Item = { kind: "row"; row: Row } | { kind: "fold"; key: string; rows: Row[] };

/**
 * Shown before every merge or update, like a diff: the page with added blocks marked `+`, deleted
 * ones `−` where they were, changed words struck out and highlighted, and each conflict in place
 * with both versions and the choices (keep the original's, the branch's, both, or write it anew).
 * Unchanged stretches fold away. The page follows the choices made; confirming merges with them,
 * and if the original changed meanwhile the new state is shown instead.
 */
export function MergeView({
  action,
  branch,
  onClose,
  onDone,
}: {
  action: "merge" | "update";
  branch: Branch;
  onClose: () => void;
  onDone: () => void;
}) {
  const [choices, setChoices] = React.useState<Record<string, Choice>>({});
  const [conflicts, setConflicts] = React.useState<BranchConflict[]>([]);
  const [preview, setPreview] = React.useState<BranchPreview | null>(null);
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [reloads, setReloads] = React.useState(0);
  const [wholePage, setWholePage] = React.useState(false);
  const [unfolded, setUnfolded] = React.useState<Set<string>>(new Set());
  const [current, setCurrent] = React.useState(0);
  const [sides, setSides] = React.useState<{ original: string | null; branch: string | null }>({ original: null, branch: null });
  const conflictRefs = React.useRef(new Map<string, HTMLDivElement>());
  const loaded = preview !== null;

  const resolutions = React.useMemo(() => toResolutions(choices, conflicts), [choices, conflicts]);
  const resolutionsKey = JSON.stringify(resolutions);

  // Typing in a text conflict waits a moment before the page follows.
  React.useEffect(() => {
    let cancelled = false;
    const timer = window.setTimeout(() => {
      branchService.preview(branch.id, action, resolutions).then(
        (next) => {
          if (cancelled) return;
          setPreview(next);
          // Conflicts stay listed once resolved, so their choice can still change.
          setConflicts((known) => {
            const added = next.conflicts.filter((conflict) => !known.some((other) => keyOf(other) === keyOf(conflict)));
            return added.length > 0 ? [...known, ...added] : known;
          });
        },
        (reason) => {
          if (!cancelled) setError(message(reason));
        },
      );
    }, loaded ? 250 : 0);
    return () => {
      cancelled = true;
      window.clearTimeout(timer);
    };
  }, [action, branch.id, resolutionsKey, reloads]); // eslint-disable-line react-hooks/exhaustive-deps

  // Who last changed each side, from their update lists.
  React.useEffect(() => {
    let cancelled = false;
    const latest = (pageId: string) =>
      historyService.entries(pageId).then(
        (page) => page.entries[0] ?? null,
        () => null,
      );
    void Promise.all([latest(branch.pageId), latest(branch.branchPageId)]).then(([original, copy]) => {
      if (cancelled) return;
      setSides({
        original: original ? `Original edited by ${original.actor?.name ?? "someone"} · ${relativeTime(original.endedAt).toLowerCase()}` : null,
        branch: copy
          ? `Branch edited by ${copy.actor?.name ?? "someone"} · ${relativeTime(copy.endedAt).toLowerCase()}`
          : `Branch created by ${branch.createdBy?.name ?? "someone"} · ${relativeTime(branch.insertedAt).toLowerCase()}`,
      });
    });
    return () => {
      cancelled = true;
    };
  }, [branch]);


  const rows = React.useMemo(() => (preview ? buildRows(branch.pageId, preview, conflicts) : []), [branch.pageId, preview, conflicts]);
  const title = rows[0];
  const content = React.useMemo(() => rows.slice(1), [rows]);
  const items = React.useMemo(() => foldRows(content, wholePage, unfolded), [content, wholePage, unfolded]);
  const numbers = React.useMemo(() => listNumbers(content), [content]);
  const conflictRows = rows.filter((row) => row.conflicts.length > 0);
  const counts = { created: 0, deleted: 0, changed: 0 };
  for (const row of rows) if (row.change && row.conflicts.length === 0) counts[row.change.kind] += 1;
  const open = conflicts.filter((conflict) => !choices[keyOf(conflict)]).length;
  const nothingToDo = preview !== null && rows.every((row) => !row.change && row.conflicts.length === 0);
  const original = branch.pageTitle || "Untitled";

  function choose(conflict: BranchConflict, choice: Choice) {
    setChoices((known) => ({ ...known, [keyOf(conflict)]: choice }));
  }

  // Conflicts never fold away, so each has a place to scroll to.
  function goTo(index: number) {
    const count = conflictRows.length;
    if (count === 0) return;
    const next = (index + count) % count;
    setCurrent(next);
    conflictRefs.current.get(conflictRows[next].id)?.scrollIntoView({ behavior: "smooth", block: "center" });
  }

  async function confirm() {
    if (!preview) return;
    setPending(true);
    setError(null);
    try {
      const result = await branchService[action](branch.id, resolutions, preview.version);
      if (result.status === "ok") {
        onDone();
        return;
      }
      setError("The pages changed while you were reviewing. Check the changes again.");
      setReloads((count) => count + 1);
    } catch (reason) {
      setError(message(reason));
    } finally {
      setPending(false);
    }
  }

  const renderConflict = (row: Row) => (
    <ConflictBox
      key={`conflict-${row.id}`}
      row={row}
      choices={choices}
      rows={rows}
      onChoose={choose}
      ref={(element) => {
        if (element) conflictRefs.current.set(row.id, element);
        else conflictRefs.current.delete(row.id);
      }}
    />
  );

  return <Modal backdropClassName="history-backdrop" className="mv-modal" aria-label={action === "merge" ? "Merge into original" : "Update from original"} onClose={onClose}>
        <header className="mv-bar">
          <strong className="mv-title-text">
            {action === "merge" ? "Merge " : "Update "}“{branch.name}”{action === "merge" ? " into " : " from "}“{original}”
          </strong>
          {preview && (
            <span className="mv-stats">
              <span data-diff="created">+{counts.created}</span> <span data-diff="deleted">−{counts.deleted}</span>{" "}
              <span data-diff="changed">~{counts.changed}</span>
              {conflicts.length > 0 && (
                <>
                  {" · "}
                  <span data-diff={open > 0 ? "conflict" : "created"}>
                    {open > 0 ? `${open} ${open === 1 ? "conflict" : "conflicts"}` : "conflicts resolved"}
                  </span>
                </>
              )}
            </span>
          )}
          <span className="mv-spacer" />
          <button className="mv-close" type="button" aria-label="Close" onClick={onClose}>
            <AppIcon icon={appIcons.close} size={18} />
          </button>
        </header>
        <div className="mv-sub">
          <span className="mv-toggle" role="group" aria-label="Show">
            <button type="button" data-selected={!wholePage} onClick={() => setWholePage(false)}>
              Changes only
            </button>
            <button type="button" data-selected={wholePage} onClick={() => setWholePage(true)}>
              Whole page
            </button>
          </span>
          {sides.original && <span>{sides.original}</span>}
          {sides.branch && <span>{sides.branch}</span>}
        </div>
        {error && <p className="branch-error mv-error">{error}</p>}
        <div className="mv-page">
          {!title ? (
            <p className="history-empty">Comparing the branch with the original…</p>
          ) : (
            <>
              {nothingToDo && <p className="mv-note">Nothing to {action === "merge" ? "merge" : "update"}: both pages have the same content.</p>}
              <h1 className="mv-heading" data-diff={title.change?.kind}>
                {title.block?.text || title.change ? <DiffText change={title.change} block={title.block} title /> : "Untitled"}
              </h1>
              {title.conflicts.length > 0 && renderConflict(title)}
              {items.map((item) =>
                item.kind === "fold" ? (
                  <button
                    key={`fold-${item.key}`}
                    className="mv-fold"
                    type="button"
                    onClick={() => setUnfolded((known) => new Set(known).add(item.key))}
                  >
                    ⋯ {item.rows.length} unchanged blocks
                  </button>
                ) : item.row.conflicts.length > 0 ? (
                  renderConflict(item.row)
                ) : (
                  <DiffRow key={item.row.id} row={item.row} number={numbers.get(item.row.id) ?? 0} />
                ),
              )}
            </>
          )}
        </div>
        <footer className="mv-footer">
          {conflictRows.length > 0 && (
            <span className="mv-nav">
              <button className="mv-button" type="button" aria-label="Previous conflict" onClick={() => goTo(current - 1)}>
                ‹
              </button>
              Conflict {Math.min(current + 1, conflictRows.length)} of {conflictRows.length}
              <button className="mv-button" type="button" aria-label="Next conflict" onClick={() => goTo(current + 1)}>
                ›
              </button>
            </span>
          )}
          {open > 0 && <span className="mv-hint">Decide every conflict to {action === "merge" ? "merge" : "update"}.</span>}
          <span className="mv-spacer" />
          <button className="mv-button" type="button" onClick={onClose}>
            Cancel
          </button>
          <button
            className="mv-button primary"
            type="button"
            disabled={pending || !preview || open > 0 || nothingToDo}
            onClick={() => void confirm()}
          >
            {pending ? "Working…" : action === "merge" ? "Merge" : "Update branch"}
          </button>
        </footer>
      </Modal>;
}

/** The merged page with deleted blocks put back where they were, and each block's change and conflicts. */
function buildRows(pageId: string, preview: BranchPreview, conflicts: BranchConflict[]): Row[] {
  const deletedAfter = new Map<string | null, BranchChange[]>();
  for (const change of preview.changes) {
    if (change.kind !== "deleted") continue;
    deletedAfter.set(change.afterId, [...(deletedAfter.get(change.afterId) ?? []), change]);
  }

  const placed: Array<HistoryBlock & { id: string }> = [];
  const seen = new Set<string>();
  const placeDeleted = (afterId: string | null) => {
    for (const change of deletedAfter.get(afterId) ?? []) {
      if (seen.has(change.blockId)) continue;
      seen.add(change.blockId);
      placed.push({ ...(change.before ?? change.after), id: change.blockId });
      placeDeleted(change.blockId);
    }
  };
  preview.blocks.forEach((block, index) => {
    seen.add(block.id);
    placed.push(block);
    placeDeleted(index === 0 ? null : block.id);
  });
  // Any left (their block before wasn't found) go last.
  for (const change of preview.changes) {
    if (change.kind === "deleted" && !seen.has(change.blockId)) {
      seen.add(change.blockId);
      placed.push({ ...(change.before ?? change.after), id: change.blockId });
    }
  }

  const changes = new Map(preview.changes.map((change) => [change.blockId, change]));
  const rows: Row[] = withDepth(pageId, placed).map((block) => {
    const change = changes.get(block.id) ?? null;
    return {
      id: block.id,
      block,
      change: visibleChange(change) ? change : null,
      conflicts: conflicts.filter((conflict) => conflict.blockId === block.id),
    };
  });

  // Conflicts on blocks the merged page leaves out (deleted on one side) still need a place.
  const shown = new Set(rows.map((row) => row.id));
  for (const conflict of conflicts) {
    if (shown.has(conflict.blockId)) continue;
    shown.add(conflict.blockId);
    rows.push({ id: conflict.blockId, block: null, change: null, conflicts: conflicts.filter((other) => other.blockId === conflict.blockId) });
  }
  return rows;
}

// Stretches of two or more unchanged blocks fold into one line, unless unfolded.
function foldRows(rows: Row[], wholePage: boolean, unfolded: Set<string>): Item[] {
  if (wholePage) return rows.map((row) => ({ kind: "row", row }));
  const items: Item[] = [];
  let run: Row[] = [];
  const flush = () => {
    if (run.length >= 2 && !unfolded.has(run[0].id)) items.push({ kind: "fold", key: run[0].id, rows: run });
    else for (const row of run) items.push({ kind: "row", row });
    run = [];
  };
  for (const row of rows) {
    if (!row.change && row.conflicts.length === 0) {
      run.push(row);
    } else {
      flush();
      items.push({ kind: "row", row });
    }
  }
  flush();
  return items;
}

function listNumbers(rows: Row[]): Map<string, number> {
  const numbers = new Map<string, number>();
  let number = 0;
  for (const row of rows) {
    number = row.block?.type === "numbered_list" ? number + 1 : 0;
    numbers.set(row.id, number);
  }
  return numbers;
}

function DiffRow({ row, number }: { row: Row; number: number }) {
  const { block, change } = row;
  if (!block) return null;
  const sign = change ? { created: "+", deleted: "−", changed: "~" }[change.kind] : "";
  const notes = changeNotes(change);

  return (
    <div className="mv-row" data-diff={change?.kind} style={{ "--block-depth": block.depth } as React.CSSProperties}>
      <span className="mv-gutter" aria-hidden="true">
        {sign}
      </span>
      {block.type === "divider" ? (
        <hr className="mv-divider" />
      ) : (
        <div className="mv-block">
          <BlockMarker block={block} number={number} />
          <div className={`block-input rich-text ${block.type}`}>
            <DiffText change={change} block={block} />
            {notes.length > 0 && <span className="mv-row-note">{notes.join(" · ")}</span>}
          </div>
        </div>
      )}
    </div>
  );
}

/** A block's text, with removed words struck out and new ones highlighted if it changed. */
function DiffText({ change, block, title = false }: { change: BranchChange | null; block: PreviewBlock | null; title?: boolean }) {
  if (change?.kind === "changed" && change.before) return <SpanDiff before={change.before.textSpans} after={change.after.textSpans} />;
  if (block?.type === "page" && !title) return <span className="history-page-link">{block.text || "Untitled"}</span>;
  return <TextSpans spans={block?.textSpans ?? change?.after.textSpans ?? []} />;
}

function SpanDiff({ before, after }: { before: TextSpan[]; after: TextSpan[] }) {
  return (
    <>
      {spanDiff(before, after).map((run, index) =>
        run.kind === "same" ? (
          <TextSpans key={index} spans={run.spans} />
        ) : (
          <span key={index} className="mv-word" data-diff={run.kind}>
            <TextSpans spans={run.spans} />
          </span>
        ),
      )}
    </>
  );
}

/** One block's conflicts: the original's and the branch's version of each field, and the choices. */
const ConflictBox = React.forwardRef<
  HTMLDivElement,
  {
    row: Row;
    choices: Record<string, Choice>;
    rows: Row[];
    onChoose: (conflict: BranchConflict, choice: Choice) => void;
  }
>(function ConflictBox({ row, choices, rows, onChoose }, ref) {
  const resolved = row.conflicts.every((conflict) => choices[keyOf(conflict)]);
  const deleting = row.conflicts.some((conflict) => conflict.field === "alive");
  const byId = new Map(rows.flatMap((other) => (other.block ? [[other.id, other.block] as const] : [])));

  return (
    <div className="mv-conflict" data-resolved={resolved} ref={ref} style={{ "--block-depth": row.block?.depth ?? 0 } as React.CSSProperties}>
      <div className="mv-conflict-head">
        <strong>{resolved ? "Resolved" : "Conflict"}</strong>
        <span>{deleting ? "deleted on one side, changed on the other" : "both pages changed this block"}</span>
      </div>
      {row.conflicts.map((conflict) => {
        const choice = choices[keyOf(conflict)];
        const text = conflict.field === "text";
        return (
          <div key={keyOf(conflict)} className="mv-conflict-field">
            {(row.conflicts.length > 1 || !text) && <div className="mv-field-label">{fieldLabel(conflict.field)}</div>}
            <ConflictSide label="original" side="main" conflict={conflict} byId={byId} selected={choice?.choice === "main" || choice?.choice === "both"} />
            <ConflictSide label="branch" side="branch" conflict={conflict} byId={byId} selected={choice?.choice === "branch" || choice?.choice === "both"} />
            {choice?.choice === "edit" && (
              <textarea
                className="mv-edit"
                aria-label="Merged text"
                autoFocus
                value={choice.text}
                onChange={(event) => onChoose(conflict, { choice: "edit", text: event.currentTarget.value })}
              />
            )}
            <div className="mv-actions">
              <button type="button" className="mv-button" data-selected={choice?.choice === "main"} onClick={() => onChoose(conflict, { choice: "main" })}>
                Keep original
              </button>
              <button type="button" className="mv-button" data-selected={choice?.choice === "branch"} onClick={() => onChoose(conflict, { choice: "branch" })}>
                Keep branch
              </button>
              {text && (
                <>
                  <button type="button" className="mv-button" data-selected={choice?.choice === "both"} onClick={() => onChoose(conflict, { choice: "both" })}>
                    Keep both
                  </button>
                  <button
                    type="button"
                    className="mv-button"
                    data-selected={choice?.choice === "edit"}
                    onClick={() => choice?.choice !== "edit" && onChoose(conflict, { choice: "edit", text: plain(conflict.main) })}
                  >
                    Edit…
                  </button>
                </>
              )}
            </div>
          </div>
        );
      })}
      {resolved && (
        <div className="mv-side" data-side="result">
          <span className="mv-side-label">result</span>
          <span className="mv-side-value">{row.block ? <TextSpans spans={row.block.textSpans} /> : <em>Deleted</em>}</span>
        </div>
      )}
    </div>
  );
});

function ConflictSide({
  label,
  side,
  conflict,
  byId,
  selected,
}: {
  label: string;
  side: "main" | "branch";
  conflict: BranchConflict;
  byId: Map<string, PreviewBlock>;
  selected: boolean;
}) {
  const value = conflict[side];
  return (
    <div className="mv-side" data-side={side} data-selected={selected}>
      <span className="mv-side-label">{label}</span>
      <span className="mv-side-value">
        {conflict.field === "text" ? (
          <SpanDiff before={(conflict.base as TextSpan[] | null) ?? []} after={(value as TextSpan[] | null) ?? []} />
        ) : (
          <ConflictValue conflict={conflict} value={value} byId={byId} />
        )}
      </span>
    </div>
  );
}

function toResolutions(choices: Record<string, Choice>, conflicts: BranchConflict[]): ConflictChoice[] {
  return conflicts.flatMap((conflict): ConflictChoice[] => {
    const choice = choices[keyOf(conflict)];
    const target = { blockId: conflict.blockId, field: conflict.field };
    if (!choice) return [];
    if (choice.choice === "edit") return [{ ...target, choice: "value", spans: [{ insert: choice.text }] }];
    if (choice.choice === "both") {
      const spans = [...((conflict.main as TextSpan[] | null) ?? []), { insert: " " }, ...((conflict.branch as TextSpan[] | null) ?? [])];
      return [{ ...target, choice: "value", spans }];
    }
    return [{ ...target, choice: choice.choice }];
  });
}

// A change worth showing: anything but a block whose only change is its children list, unless the
// order of the children it kept changed.
function visibleChange(change: BranchChange | null): boolean {
  if (!change) return false;
  if (change.kind !== "changed" || !change.before) return true;
  return JSON.stringify(change.before.textSpans) !== JSON.stringify(change.after.textSpans) || changeNotes(change).length > 0;
}

// What changed besides the text, in words.
function changeNotes(change: BranchChange | null): string[] {
  if (!change || change.kind !== "changed" || !change.before) return [];
  const { before, after } = change;
  const notes: string[] = [];
  if (before.type !== after.type) notes.push(`${blockTypeLabel(before.type)} → ${blockTypeLabel(after.type)}`);
  const keys = new Set([...Object.keys(before.properties), ...Object.keys(after.properties)]);
  for (const key of keys) {
    if (JSON.stringify(before.properties[key]) === JSON.stringify(after.properties[key])) continue;
    notes.push(key === "checked" ? (after.properties.checked ? "Checked" : "Unchecked") : `${key} changed`);
  }
  if (before.parentId !== after.parentId) notes.push("Moved");
  const kept = after.children.filter((id) => before.children.includes(id));
  if (JSON.stringify(before.children.filter((id) => after.children.includes(id))) !== JSON.stringify(kept)) notes.push("Blocks inside reordered");
  return notes;
}

function ConflictValue({ conflict, value, byId }: { conflict: BranchConflict; value: unknown; byId: Map<string, PreviewBlock> }) {
  const field = conflict.field;

  if (field === "alive") return <>{value ? "Kept" : <em>Deleted</em>}</>;
  if (field === "type") return <>{blockTypeLabel(value as string)}</>;
  if (field === "place") {
    const place = value as { parentId: string | null; after: string | null } | null;
    if (!place) return <em>Not placed</em>;
    const after = place.after ? byId.get(place.after) : null;
    const parent = place.parentId ? byId.get(place.parentId) : null;
    return <>{after ? `After “${after.text || blockTypeLabel(after.type)}”` : `First in ${parent ? `“${parent.text || "Untitled"}”` : "its parent"}`}</>;
  }
  return <>{value === undefined || value === null ? <em>Not set</em> : JSON.stringify(value)}</>;
}

function fieldLabel(field: string): string {
  if (field === "text") return "Text";
  if (field === "alive") return "Deleted or kept";
  if (field === "type") return "Block type";
  if (field === "place") return "Position";
  if (field.startsWith("property:")) return field.slice("property:".length);
  return field;
}

function blockTypeLabel(type: string | null | undefined): string {
  if (!type) return "Block";
  const name = type.replace(/_/g, " ");
  return name.charAt(0).toUpperCase() + name.slice(1);
}

function plain(value: unknown): string {
  return ((value as TextSpan[] | null) ?? []).map((span) => span.insert).join("");
}

function message(reason: unknown): string {
  return reason instanceof Error ? reason.message : "Something went wrong";
}
