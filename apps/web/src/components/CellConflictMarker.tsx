import React from "react";
import type { LocalSnapshot } from "db-js";
import { cellText } from "../cellText.mjs";
import type { CellConflict, TableField, TableSyncResponse } from "../client/schema";
import { errorMessage, tableService, unsentService } from "../services";
import { useUnsentStore } from "../unsentStore";
import { Popover, TriggerButton } from "./overlays";

/**
 * Marks a cell whose value the user changed while someone else did: it holds the other's, and
 * the user picks one.
 */
export function CellConflictMarker({
  conflicts,
  data,
  field,
  value,
  people,
  canEdit,
  local,
  onMutate,
}: {
  conflicts: CellConflict[];
  data: LocalSnapshot;
  field: TableField;
  /** What the cell holds, as shown. */
  value: unknown;
  people: TableSyncResponse["people"];
  canEdit: boolean;
  local: boolean;
  onMutate: (mutation: () => Promise<void>) => Promise<boolean | void>;
}) {
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const names = Object.fromEntries([
    ...field.options.map((option) => [option.id, option.name] as const),
    ...(field.type === "person" ? (people ?? []).map((person) => [person.id, person.name ?? ""] as const) : []),
  ]);
  const text = (shown: unknown) => cellText(field.type, shown, names, field.config) || "Empty";

  async function resolve(action: () => Promise<unknown>): Promise<void> {
    setBusy(true);
    setError(null);
    try {
      await action();
    } catch (reason) {
      setError(errorMessage(reason));
    } finally {
      setBusy(false);
    }
  }

  return (
    <Popover
      aria-label="Changed by someone else"
      className="cell-conflict"
      trigger={
        <TriggerButton className="cell-conflict-marker" aria-label={`${field.name} was changed by someone else too`}>
          <span aria-hidden="true">!</span>
        </TriggerButton>
      }
    >
      {(close) => (
        <>
          <p>Someone else changed this cell while you did.</p>
          <dl>
            <dt>In the table</dt>
            <dd>{text(value)}</dd>
          </dl>
          {error && <p className="cell-conflict-error" role="alert">{error}</p>}
          {conflicts.map((conflict) => (
            <React.Fragment key={conflict.id}>
              <dl>
                <dt>Yours</dt>
                <dd>{text(conflict.value)}</dd>
              </dl>
              <div className="cell-conflict-actions">
                <button type="button" className="trash-action-btn" disabled={busy} onClick={() => void resolve(() => unsentService.dismissConflict(conflict).then(close))}>
                  Keep current
                </button>
                <button
                  type="button"
                  className="trash-action-btn"
                  disabled={busy || !canEdit}
                  onClick={() =>
                    void resolve(async () => {
                      await onMutate(() => takeMine(data, conflict, value, local));
                      close();
                    })
                  }
                >
                  Use mine
                </button>
              </div>
            </React.Fragment>
          ))}
        </>
      )}
    </Popover>
  );
}

/** Writes the user's value into the cell, if it still holds `current`; the conflict goes once that's done. */
export function takeMine(data: LocalSnapshot, conflict: CellConflict, current: unknown, local: boolean): Promise<void> {
  return tableService
    .setCell(data, conflict.tableId, conflict.rowId, conflict.fieldId, conflict.value as Parameters<typeof tableService.setCell>[4], {
      local,
      base: current ?? null,
      conflictId: conflict.id,
      // The page open now may be another one than the table's: the server checks the table.
      required: [],
    })
    .then(() => {
      const { conflicts, set } = useUnsentStore.getState();
      const key = `${conflict.rowId}:${conflict.fieldId}`;
      const left = (conflicts[key] ?? []).filter((other) => other.id !== conflict.id);
      const { [key]: _resolved, ...others } = conflicts;
      set({ conflicts: left.length > 0 ? { ...others, [key]: left } : others });
    });
}
