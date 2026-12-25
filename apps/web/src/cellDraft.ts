import React from "react";
import { unsentService } from "./services";
import { useAppStore } from "./appStore";
import { useTableStore } from "./tableStore";
import type { TableField } from "./client/schema";

/** `false`: it wasn't saved. */
export type Saved = boolean | void;

type Edit = {
  base: string;
  text: string;
  /** The text of it this device has stored. */
  kept: string | null;
  keep: () => Promise<boolean>;
};

/** The edits of this tab's cells that aren't saved yet. */
const typing = new Set<Edit>();

/**
 * Stores what's typed and isn't yet. Whether closing the tab now would lose text: some isn't stored,
 * or (`inMemory`) what's stored goes with the tab.
 */
export function keepTypedText(inMemory: boolean): boolean {
  const changed = [...typing].filter((edit) => edit.text !== edit.base);
  const unkept = changed.filter((edit) => edit.kept !== edit.text);
  for (const edit of unkept) void edit.keep();
  return (inMemory ? changed : unkept).length > 0;
}

/**
 * The text typed into a cell. It's kept on this device while typing, so a tab that closes loses
 * nothing (`Unsent`), and what others write meanwhile doesn't replace it. `save` gets the text and
 * what the cell held when typing began.
 */
export function useCellDraft(
  cell: { field: TableField; rowId: string } | null,
  value: string,
  save: (next: string, base: string) => Promise<Saved>,
) {
  const [draft, setDraft] = React.useState(value);
  const [unsaved, setUnsaved] = React.useState(false);
  // The edit under way: what the cell held when it began, and what's typed.
  const edit = React.useRef<Edit | null>(null);
  const timer = React.useRef<number | undefined>(undefined);
  const stored = React.useRef(false);
  const latest = React.useRef({ cell, value, save });
  latest.current = { cell, value, save };

  React.useEffect(() => {
    if (!edit.current) setDraft(value);
  }, [value]);

  /** Stores the edit's text on this device; whether that worked. `left`: it's listed, for it can't be saved. */
  const keep = React.useCallback((kept: Edit, left = false): Promise<boolean> => {
    const target = latest.current.cell;
    const workspaceId = useAppStore.getState().auth.workspaceId;
    if (!target || !workspaceId) return Promise.resolve(false);
    stored.current = true;
    const { field, rowId } = target;
    const { text } = kept;
    const title = useTableStore.getState().tables[field.tableId]?.values.find((item) => item.rowId === rowId && item.type === "title")?.value;
    return unsentService
      .saveDraft(
        {
          workspaceId,
          tableId: field.tableId,
          rowId,
          fieldId: field.id,
          value: text,
          base: kept.base || null,
          labels: {
            fields: { [field.id]: { name: field.name, type: field.type } },
            ...(typeof title === "string" ? { rows: { [rowId]: title } } : {}),
          },
        },
        { left },
      )
      .then(
        () => {
          kept.kept = text;
          return true;
        },
        () => false,
      );
  }, []);

  const start = React.useCallback(() => {
    if (!edit.current) {
      const started: Edit = { base: latest.current.value, text: latest.current.value, kept: null, keep: () => keep(started) };
      typing.add((edit.current = started));
    }
    return edit.current;
  }, [keep]);

  /** Ends the edit; what was typed, for `settle`, or `null` when that's what the cell held already. */
  const take = React.useCallback(() => {
    const ended = edit.current;
    window.clearTimeout(timer.current);
    edit.current = null;
    setUnsaved(false);
    if (ended && ended.text !== ended.base) return ended;
    if (ended) typing.delete(ended);
    return null;
  }, []);

  const drop = React.useCallback(() => {
    const target = latest.current.cell;
    if (!target || !stored.current || edit.current) return;
    stored.current = false;
    void unsentService.dropDraft(target.rowId, target.field.id).catch(() => undefined);
  }, []);

  /** Saves an ended edit with `saving`; one that can't be saved stays in the unsaved changes. */
  const settle = React.useCallback(
    async (ended: Edit, saving: () => Promise<Saved>) => {
      // Until it's saved, which takes the draft along (`applyLocalTransaction`).
      if (ended.kept !== ended.text) void keep(ended);
      const saved = await saving().catch(() => false);
      if (saved !== false) {
        typing.delete(ended);
        return drop();
      }
      if (await keep(ended, true)) {
        typing.delete(ended);
        if (!edit.current) setDraft(latest.current.value);
        return drop();
      }
      // Not even that can be stored: it stays in the cell, to be copied or saved again.
      if (edit.current) return;
      edit.current = ended;
      setDraft(ended.text);
      setUnsaved(true);
    },
    [drop, keep],
  );

  const commit = React.useCallback(() => {
    const editing = edit.current !== null;
    const ended = take();
    if (ended) void settle(ended, () => latest.current.save(ended.text, ended.base));
    else if (editing) {
      drop();
      setDraft(latest.current.value);
    }
  }, [drop, settle, take]);

  React.useEffect(() => {
    const onHidden = () => {
      if (document.visibilityState === "hidden") keepTypedText(false);
    };
    document.addEventListener("visibilitychange", onHidden);
    return () => {
      document.removeEventListener("visibilitychange", onHidden);
      // Taken off the screen while typing (scrolled away, another page): saved as when leaving it.
      const ended = take();
      if (ended) void settle(ended, () => latest.current.save(ended.text, ended.base));
    };
  }, [settle, take]);

  return {
    draft,
    /** The draft couldn't be saved nor stored: it's only here. */
    unsaved,
    begin() {
      start();
    },
    change(text: string) {
      start().text = text;
      setDraft(text);
      window.clearTimeout(timer.current);
      timer.current = window.setTimeout(() => void (edit.current && keep(edit.current)), 400);
    },
    commit,
    cancel() {
      const ended = take();
      if (ended) typing.delete(ended);
      drop();
      setDraft(latest.current.value);
    },
    take,
    settle,
  };
}
