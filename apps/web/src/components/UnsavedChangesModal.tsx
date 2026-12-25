import React from "react";
import type { LocalSnapshot, OutboxTransaction } from "db-js";
import type { Operation } from "protocol-js";
import { cellText } from "../cellText.mjs";
import type { CellConflict } from "../client/schema";
import { appIcons } from "../icons";
import { appCallService, errorMessage, syncService, tableService, unsentService } from "../services";
import { undecidedCount, useUnsentStore } from "../unsentStore";
import { AppIcon } from "./AppIcon";
import { takeMine } from "./CellConflictMarker";
import { Modal } from "./overlays";

type Entry = {
  key: string;
  title: string;
  where?: string;
  /** What the person entered, shown and copied. */
  text: string;
  reason: string;
  /** Sends or applies it (again). */
  retry?: { label: string; run: () => Promise<unknown> };
  discard: { label: string; run: () => Promise<unknown> };
};

/** What was entered on this device and the server doesn't have: nothing here goes without being discarded. */
export function UnsavedChangesModal({ data, onClose }: { data: LocalSnapshot; onClose: () => void }) {
  const changes = useUnsentStore((state) => state.changes);
  const conflicts = useUnsentStore((state) => state.conflicts);
  const persistent = useUnsentStore((state) => state.persistent);
  const [busy, setBusy] = React.useState<string | null>(null);
  const [confirming, setConfirming] = React.useState<string | null>(null);
  const [copied, setCopied] = React.useState<string | null>(null);
  const [error, setError] = React.useState<string | null>(null);

  React.useEffect(() => {
    void unsentService.refresh();
    void unsentService.loadConflicts();
  }, []);

  const flush = () => syncService.flushOutbox(data.workspace.id, data.actor.id).then(() => unsentService.refresh());

  const entries: Entry[] = [
    ...Object.values(conflicts).flat().map((conflict) => conflictEntry(data, conflict)),
    ...(changes?.transactions ?? []).map((transaction): Entry => ({
      key: transaction.id,
      ...describeTransaction(transaction),
      reason: transaction.lastError ?? "The server refused it",
      retry: {
        label: "Try again",
        run: () => unsentService.retry(transaction.clientTransactionId, transaction.status === "kept").then(flush),
      },
      discard: { label: "Discard", run: () => unsentService.discard(transaction.clientTransactionId) },
    })),
    ...(changes?.merges ?? []).map((merge): Entry => ({
      key: merge.clientMergeId,
      title: merge.title || "Untitled",
      where: "Page",
      text: merge.text,
      reason: merge.lastError ?? "The server refused it",
      discard: { label: "Discard", run: () => unsentService.discardMerge(merge.clientMergeId) },
    })),
    ...(changes?.calls ?? []).map((call): Entry => ({
      key: call.requestId,
      title: call.name,
      where: "App",
      text: callText(call.args),
      reason: call.lastError ?? "There was no answer",
      // An action may have done its work before it failed: only the app can tell whether to run it again.
      ...(call.kind === "mutation" ? { retry: { label: "Try again", run: () => appCallService.retry(call) } } : {}),
      discard: { label: "Discard", run: () => unsentService.discardCall(call.requestId) },
    })),
    ...(changes?.drafts ?? []).map((draft): Entry => {
      const drop = () => unsentService.dropDraft(draft.rowId, draft.fieldId, draft.tabId);
      return {
        key: `${draft.rowId}:${draft.fieldId}:${draft.tabId}`,
        title: draft.labels?.fields?.[draft.fieldId]?.name ?? "A cell",
        where: whereOf(draft.labels?.table, draft.labels?.rows?.[draft.rowId]),
        text: draft.value,
        reason: "Typed, but not saved",
        retry: {
          label: "Save",
          run: () =>
            tableService
              .setCell(data, draft.tableId, draft.rowId, draft.fieldId, draft.value || null, { local: true, base: draft.base, required: [] })
              .then(drop),
        },
        discard: { label: "Discard", run: drop },
      };
    }),
  ];

  async function run(key: string, action: () => Promise<unknown>): Promise<void> {
    setBusy(key);
    setConfirming(null);
    setError(null);
    try {
      await action();
    } catch (reason) {
      setError(errorMessage(reason));
    } finally {
      setBusy(null);
      void unsentService.refresh();
    }
  }

  return (
    <Modal backdropClassName="trash-backdrop" className="trash-modal" aria-label="Unsaved changes" onClose={onClose}>
      <div className="trash-modal-header">
        <div className="trash-modal-title">
          <AppIcon icon={appIcons.alertCircle} size={18} />
          <h2>Unsaved changes</h2>
        </div>
        <button type="button" className="trash-modal-close" aria-label="Close" onClick={onClose}>
          <AppIcon icon={appIcons.close} size={16} />
        </button>
      </div>

      {persistent === false && (
        <div className="trash-retention-banner">
          <span>This browser doesn't let the app store data. What isn't saved is lost when you close this tab.</span>
        </div>
      )}
      {changes !== null && changes.waiting > 0 && (
        <div className="trash-retention-banner">
          <span>
            {changes.waiting === 1 ? "1 more change is" : `${changes.waiting} more changes are`} waiting to be sent, as soon as you're online.
          </span>
        </div>
      )}
      {error && <div className="trash-error" role="alert">{error}</div>}

      <div className="trash-list">
        {entries.length === 0 ? (
          <div className="trash-empty-state">{changes === null ? "Loading…" : "Nothing needs your attention."}</div>
        ) : (
          entries.map((entry) => (
            <div key={entry.key} className="trash-row unsaved-row">
              <div className="trash-row-body">
                <div className="trash-row-title-line">
                  <span className="trash-row-title">{entry.title}</span>
                  {entry.where && <span className="trash-row-location">{entry.where}</span>}
                </div>
                <pre className="unsaved-text">{entry.text || "Empty"}</pre>
                <div className="trash-row-meta">{entry.reason}</div>
              </div>
              <div className="trash-row-actions">
                <button
                  type="button"
                  className="trash-action-btn"
                  onClick={() =>
                    void copyText(entry.text).then(
                      () => setCopied(entry.key),
                      () => setError("The text couldn't be copied. Select it to copy it yourself."),
                    )
                  }
                >
                  {copied === entry.key ? "Copied" : "Copy"}
                </button>
                {entry.retry && confirming !== entry.key && (
                  <button type="button" className="trash-action-btn" disabled={busy !== null} onClick={() => void run(entry.key, entry.retry!.run)}>
                    {entry.retry.label}
                  </button>
                )}
                {confirming === entry.key && (
                  <button type="button" className="trash-action-btn" onClick={() => setConfirming(null)}>
                    Cancel
                  </button>
                )}
                <button
                  type="button"
                  className={confirming === entry.key ? "trash-action-btn is-danger-solid" : "trash-action-btn is-danger"}
                  disabled={busy !== null}
                  onClick={() => (confirming === entry.key ? void run(entry.key, entry.discard.run) : setConfirming(entry.key))}
                >
                  {confirming === entry.key ? `${entry.discard.label} for good` : entry.discard.label}
                </button>
              </div>
            </div>
          ))
        )}
      </div>
    </Modal>
  );
}

/** Asked before signing out with changes only this device has. */
export function SignOutDialog({ count, onCancel, onSignOut }: { count: number; onCancel: () => void; onSignOut: (discard: boolean) => void }) {
  return (
    <Modal backdropClassName="trash-backdrop" className="trash-modal sign-out-dialog" aria-label="Sign out" onClose={onCancel}>
      <div className="trash-modal-header">
        <div className="trash-modal-title">
          <h2>{count === 1 ? "1 change isn't saved" : `${count} changes aren't saved`}</h2>
        </div>
      </div>
      <p>
        Only this device has {count === 1 ? "it" : "them"}. If you keep {count === 1 ? "it" : "them"} here, {count === 1 ? "it's" : "they're"} sent when you sign in on
        this device again. On a device you share, others who can use this browser could read {count === 1 ? "it" : "them"}.
      </p>
      <div className="sign-out-actions">
        <button type="button" className="trash-action-btn" onClick={onCancel}>Cancel</button>
        <button type="button" className="trash-action-btn is-danger" onClick={() => onSignOut(true)}>Discard and sign out</button>
        <button type="button" className="trash-action-btn" onClick={() => onSignOut(false)}>Keep and sign out</button>
      </div>
    </Modal>
  );
}

/** Beside the sync status: what needs the person's attention, and a warning when nothing can be stored. */
export function UnsavedChangesButton() {
  const count = useUnsentStore((state) => undecidedCount(state));
  const memoryOnly = useUnsentStore((state) => state.persistent === false);
  if (count === 0 && !memoryOnly) return null;
  return (
    <button type="button" className="unsaved-changes-button" onClick={() => useUnsentStore.getState().set({ open: true })}>
      {count > 0 ? `${count} unsaved` : "Offline storage off"}
    </button>
  );
}

function conflictEntry(data: LocalSnapshot, conflict: CellConflict): Entry {
  const names = Object.fromEntries((conflict.options ?? []).map((option) => [option.id, option.name]));
  const current = cellText(conflict.fieldType, conflict.current, names) || "empty";
  return {
    key: conflict.id,
    title: conflict.fieldName ?? "A cell",
    where: conflict.available ? whereOf(conflict.tableName ?? undefined, conflict.rowTitle ?? undefined) : undefined,
    text: cellText(conflict.fieldType, conflict.value, names),
    reason: conflict.available ? `Someone else changed it too. The table has: ${current}` : "Someone else changed it too, and you can't see the cell anymore",
    ...(conflict.available ? { retry: { label: "Use mine", run: () => takeMine(data, conflict, conflict.current, true) } } : {}),
    discard: { label: conflict.available ? "Keep current" : "Discard", run: () => unsentService.dismissConflict(conflict) },
  };
}

async function copyText(text: string): Promise<void> {
  if (navigator.clipboard) return navigator.clipboard.writeText(text);
  // Without https there's no clipboard API.
  const area = document.createElement("textarea");
  area.value = text;
  area.style.position = "fixed";
  area.style.opacity = "0";
  // Inside the dialog, which keeps the focus to itself.
  (document.querySelector(".trash-modal") ?? document.body).append(area);
  area.select();
  const copied = document.execCommand("copy");
  area.remove();
  if (!copied) throw new Error("Not copied");
}

function whereOf(table?: string, row?: string): string | undefined {
  return [table, row].filter(Boolean).join(" · ") || undefined;
}

function describeTransaction({ operations, labels }: OutboxTransaction): Pick<Entry, "title" | "where" | "text"> {
  const all = operations as Operation[];
  const lines = all.map((operation) => {
    const args = (operation.args ?? {}) as Record<string, unknown>;
    const field = typeof args.fieldId === "string" ? labels?.fields?.[args.fieldId] : undefined;
    const row = typeof args.rowId === "string" ? labels?.rows?.[args.rowId] : undefined;
    if (operation.command === "setTableCell") {
      return { title: field?.name ?? "A cell", row, text: cellText(field?.type ?? "text", args.value, field?.options ?? {}) };
    }
    if (operation.command === "addTableRelation") return { title: field?.name ?? "A relation", row, text: "A linked row" };
    if (operation.command === "createTableRow" || operation.command === "duplicateTableRow") return { title: "A new row", row, text: "" };
    if (operation.command === "restoreTableRow") return { title: "A restored row", row, text: "" };
    // Others (fields, views, pages): what was entered is among their arguments.
    return { title: typeof args.name === "string" ? args.name : "A change", row, text: callText(args) };
  });
  const [first] = lines;
  if (lines.length === 1) return { title: first.title, where: whereOf(labels?.table, first.row), text: first.text };
  return {
    title: `${lines.length} changes`,
    where: whereOf(labels?.table),
    text: lines.map((line) => [line.row, line.title, line.text || "Empty"].filter(Boolean).join("\t")).join("\n"),
  };
}

/** A call's arguments, one per line. */
function callText(args: unknown): string {
  if (typeof args !== "object" || args === null) return String(args ?? "");
  return Object.entries(args)
    .filter(([, value]) => value !== undefined && value !== null)
    .map(([name, value]) => `${name}: ${typeof value === "string" ? value : JSON.stringify(value)}`)
    .join("\n");
}
