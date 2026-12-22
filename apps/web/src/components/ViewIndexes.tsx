import React from "react";
import { appIcons } from "../icons";
import type { ViewQuery } from "../client/Tables";
import { tableService, type IndexSpec, type TableField, type ViewIndexStatus } from "../services";
import { AppIcon } from "./AppIcon";
import { describeFilter, describeSort } from "./ViewQueryBar";
import { Modal } from "./overlays";

type Check = { status: "loading" } | { status: "failed"; reason: string } | { status: "ready"; check: ViewIndexStatus };

/**
 * How fast a view is read as its bar sets it (`Backend.Tables.RowIndexes.status/2`),
 * checked again each time its filter or sort changes. `null` until the first answer, and for
 * who can't manage the table's indexes.
 */
export function useIndexCheck(workspaceId: string | null, tableId: string | null, viewId: string, query: ViewQuery | undefined, queryKey: string, enabled: boolean) {
  const [check, setCheck] = React.useState<Check | null>(null);
  const [version, setVersion] = React.useState(0);

  React.useEffect(() => {
    if (!enabled || !workspaceId || !tableId) return;
    let active = true;
    setCheck({ status: "loading" });
    // The filter changes as its value is typed.
    const timer = window.setTimeout(() => {
      tableService.indexCheck(workspaceId, tableId, viewId, query).then(
        (next) => active && setCheck({ status: "ready", check: next }),
        (reason) => active && setCheck({ status: "failed", reason: reason instanceof Error ? reason.message : "Failed to check the indexes" }),
      );
    }, 300);
    return () => {
      active = false;
      window.clearTimeout(timer);
    };
  }, [enabled, workspaceId, tableId, viewId, queryKey, version]);

  // An index is filled in the background: check again, keeping the answer shown, until it is built.
  const building = check?.status === "ready" && check.check.indexes.some((index) => index.building) ? check : null;
  React.useEffect(() => {
    if (!building || !workspaceId || !tableId) return;
    let active = true;
    const timer = window.setTimeout(() => {
      tableService.indexCheck(workspaceId, tableId, viewId, query).then(
        (next) => active && setCheck({ status: "ready", check: next }),
        () => active && setCheck({ ...building }),
      );
    }, 2000);
    return () => {
      active = false;
      window.clearTimeout(timer);
    };
  }, [building]);

  return { check: enabled ? check : null, refresh: () => setVersion((value) => value + 1) };
}

/** In a view's bar: Index (fast), Partial index or No index. */
export function IndexIndicator({ check, onOpen }: { check: Check; onOpen: () => void }) {
  const { label, tone } = headline(check);
  return (
    <button type="button" className="view-index-indicator" data-tone={tone} onClick={onOpen}>
      <span className="view-index-dot" aria-hidden="true" />
      <span>{label}</span>
    </button>
  );
}

function headline(check: Check): { label: string; tone: "good" | "part" | "bad" | "neutral" } {
  if (check.status !== "ready") return { label: "Index…", tone: "neutral" };
  if (check.check.level === "full") return { label: "Index", tone: "good" };
  if (check.check.level === "partial") return { label: "Partial index", tone: "part" };
  return { label: "No index", tone: "bad" };
}

/**
 * Every index of the table, each field green where the view uses it and red where not; then, in
 * red, what is read without an index.
 */
export function IndexDialog({ workspaceId, tableId, fields, people, check, onClose, onChanged, onOpenTable }: {
  workspaceId: string;
  tableId: string;
  fields: readonly TableField[];
  people: readonly { id: string; name: string }[];
  check: Check;
  onClose: () => void;
  /** After an index was added: check again. */
  onChanged: () => void;
  onOpenTable: () => void;
}) {
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const name = (id: string) => fields.find((field) => field.id === id)?.name ?? "Deleted field";


  async function add(index: IndexSpec) {
    setBusy(true);
    setError(null);
    try {
      await tableService.createIndex(workspaceId, tableId, index);
      onChanged();
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Failed to add the index");
    } finally {
      setBusy(false);
    }
  }

  const status = check.status === "ready" ? check.check : null;
  const { label, tone } = headline(check);
  const chip = (field: { fieldId: string; direction: "asc" | "desc" }, used: boolean | null, key: number) => (
    <span key={key} className="view-index-chip" data-used={used === null ? undefined : String(used)}>
      {name(field.fieldId)}{field.direction === "desc" ? " ↓" : ""}
    </span>
  );

  return <Modal backdropClassName="table-task-modal-backdrop" className="table-task-modal view-index-modal" aria-labelledby="view-index-title" onClose={onClose}>
        <div className="table-task-modal-header">
          <strong id="view-index-title" className="view-index-headline" data-tone={tone}>
            <span className="view-index-dot" aria-hidden="true" />
            {label}
          </strong>
          <button type="button" aria-label="Close" onClick={onClose}><AppIcon icon={appIcons.close} size={18} /></button>
        </div>
        {check.status === "failed" && <p className="view-settings-error" role="alert">{check.reason}</p>}
        {error && <p className="view-settings-error" role="alert">{error}</p>}
        {status && (
          <ul className="view-index-rows">
            {status.indexes.map((index) => (
              <li key={index.id} data-current={index.used ? "" : undefined}>
                {index.fields.map((field, at) => chip(field, field.used, at))}
                {index.building && <small className="view-index-building">Building…</small>}
              </li>
            ))}
            {(status.unindexed.conditions.length > 0 || status.unindexed.orderBy.length > 0) && (
              <li data-unindexed="">
                {status.unindexed.conditions.map((condition, at) => (
                  <span key={at} className="view-index-chip" data-used="false">{describeFilter(condition, fields, people)}</span>
                ))}
                {status.unindexed.orderBy.length > 0 && (
                  <span className="view-index-chip" data-used="false">{describeSort(status.unindexed.orderBy, fields)}</span>
                )}
              </li>
            )}
            {status.suggestion && (
              <li data-new="">
                {status.suggestion.fields.map((field, at) => chip(field, null, at))}
                <button type="button" className="view-query-save" disabled={busy} onClick={() => void add(status.suggestion!)}>
                  {busy ? "Adding…" : "Add"}
                </button>
              </li>
            )}
          </ul>
        )}
        <div className="view-index-footer">
          <button type="button" className="view-query-link" onClick={onOpenTable}>Table indexes</button>
        </div>
      </Modal>;
}
