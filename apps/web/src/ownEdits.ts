import type { Operation } from "protocol-js";

/** How long after the server took an edit views may still show the cell as it was before. */
const staleViewMs = 5_000;
/** Edits another tab sent are never heard of here: they count this long once nothing is waiting. */
const unheardMs = 30_000;

/**
 * One edit: what the cell showed when it was made, and what it wrote. `seen`: views have shown it
 * since, so it only waits for its answer.
 */
type Edit = { seen: boolean; shown: string; value: unknown; at: number; writtenAt: number | null };

export const cellKey = (rowId: unknown, fieldId: unknown): string => `${String(rowId)}:${String(fieldId)}`;

/**
 * This tab's own edits of cells, which views may not show yet: the next edit of such a cell was
 * made on the last one, whatever the view showed, and must not conflict with it.
 */
export class OwnEdits {
  /** By cell, each made on the one before. */
  private readonly edits = new Map<string, Edit[]>();

  /** Remembers the edit; the value the server should find in the cell for it to be written. */
  next(rowId: string, fieldId: string, base: unknown, value: unknown, waiting: boolean, now = Date.now()): unknown {
    const key = cellKey(rowId, fieldId);
    const earlier = this.edits.get(key) ?? [];
    const last = earlier.at(-1);
    const current = last && !last.seen && (last.writtenAt === null ? waiting || now - last.at < unheardMs : now - last.writtenAt < staleViewMs) ? last : null;
    const shown = JSON.stringify(base ?? null);
    const stale = base !== undefined && current !== null && earlier.some((edit) => !edit.seen && edit.shown === shown);
    // An edit without a base is of a cell just created: what it writes is what comes next.
    const goesOn = current !== null && (stale || base === undefined);
    const before = goesOn ? earlier : earlier.filter((edit) => edit.writtenAt === null && (waiting || now - edit.at < unheardMs)).map((edit) => ({ ...edit, seen: true }));
    this.edits.set(key, [...before, { seen: false, shown, value, at: now, writtenAt: null }]);
    return stale ? current.value : base;
  }

  /** The edits couldn't even be stored: as if they weren't made. */
  cancel(operations: Operation[]): void {
    for (const { key, value } of cells(operations)) {
      const edits = this.edits.get(key) ?? [];
      const last = edits.at(-1);
      if (last && last.writtenAt === null && same(last.value, value)) this.keep(key, edits.slice(0, -1));
    }
  }

  /**
   * The server answered: `written` tells of each cell (`cellKey`) whether it has the edit's value;
   * not if it was refused or conflicted.
   */
  settled(operations: Operation[], written: (cell: string) => boolean, now = Date.now()): void {
    for (const { key, value } of cells(operations)) {
      const edits = this.edits.get(key) ?? [];
      // They're sent in the order they were made: of two with the same value it's the first.
      const index = edits.findIndex((edit) => edit.writtenAt === null && same(edit.value, value));
      if (index < 0) continue;
      if (written(key)) edits[index].writtenAt = now;
      else this.keep(key, edits.filter((_edit, at) => at !== index));
    }
  }

  private keep(key: string, edits: Edit[]): void {
    if (edits.length > 0) this.edits.set(key, edits);
    else this.edits.delete(key);
  }
}

const same = (a: unknown, b: unknown) => JSON.stringify(a ?? null) === JSON.stringify(b ?? null);

function cells(operations: Operation[]): Array<{ key: string; value: unknown }> {
  return operations.flatMap((operation) =>
    operation.command === "setTableCell" ? [{ key: cellKey(operation.args.rowId, operation.args.fieldId), value: operation.args.value }] : [],
  );
}

export const ownEdits = new OwnEdits();
