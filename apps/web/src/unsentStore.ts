import { create } from "zustand";
import type { CellConflict } from "./client/schema";
import type { UnsentChanges } from "./localStore";

type UnsentStore = {
  /** What the person has to decide on; `null` until loaded. */
  changes: UnsentChanges | null;
  /** Cells whose value here the server didn't take because someone else changed them, by `rowId:fieldId`. */
  conflicts: Record<string, CellConflict[]>;
  /** What's stored outlasts the tab; `null` until known. */
  persistent: boolean | null;
  /** The list of unsaved changes is shown. */
  open: boolean;
  set(patch: Partial<Pick<UnsentStore, "changes" | "conflicts" | "persistent" | "open">>): void;
};

export const useUnsentStore = create<UnsentStore>((set) => ({
  changes: null,
  conflicts: {},
  persistent: null,
  open: false,
  set: (patch) => set(patch),
}));

/** How many entries the list of unsaved changes has. */
export function undecidedCount({ changes, conflicts }: Pick<UnsentStore, "changes" | "conflicts">): number {
  const listed = changes ? changes.transactions.length + changes.merges.length + changes.calls.length + changes.drafts.length : 0;
  return listed + Object.values(conflicts).flat().length;
}
