import type { LocalSnapshot, StoredBlock } from "db-js";
import React from "react";
import { useStore } from "zustand";
import { createStore, type StoreApi } from "zustand/vanilla";

export type VisibleBlock = {
  id: string;
  depth: number;
  parentId: string | null;
  indexInParent: number;
  hasChildren: boolean;
};

/** Asks a block's text editor to take focus with the caret at `offset` (UTF-16, or the end). */
export type FocusRequest = { blockId: string; offset: number | "end"; seq: number };

type EditorStore = {
  blocksById: Record<string, StoredBlock>;
  collapsedBlockIds: Record<string, true>;
  /** The blocks being dragged, in the page's order: the selection, or the one whose handle it is. */
  draggedBlockIds: string[];
  focusedBlockId: string | null;
  /** Blocks selected by dragging beside them; blocks inside a selected one are in it too. */
  selectedBlockIds: Record<string, true>;
  focusRequest: FocusRequest | null;
  rootId: string | null;
  visibleBlocks: VisibleBlock[];
  setDraggedBlocks(blockIds: string[]): void;
  setSelectedBlocks(blockIds: string[]): void;
  setFocusedBlock(blockId: string | null): void;
  requestFocus(blockId: string, offset: number | "end"): void;
  setSnapshot(snapshot: LocalSnapshot): void;
  toggleCollapsed(blockId: string): void;
};

export type EditorStoreApi = StoreApi<EditorStore>;

export function createEditorStore(): EditorStoreApi {
  return createStore<EditorStore>((set) => ({
    blocksById: {},
    collapsedBlockIds: {},
    draggedBlockIds: [],
    focusedBlockId: null,
    selectedBlockIds: {},
    focusRequest: null,
    rootId: null,
    visibleBlocks: [],

    setDraggedBlocks: (draggedBlockIds) => set({ draggedBlockIds }),
    setSelectedBlocks: (blockIds) =>
      set((state) => {
        const current = Object.keys(state.selectedBlockIds);
        // Unchanged: the same object, so nothing renders again.
        if (current.length === blockIds.length && blockIds.every((id) => state.selectedBlockIds[id])) return {};
        return { selectedBlockIds: Object.fromEntries(blockIds.map((id) => [id, true as const])) };
      }),
    setFocusedBlock: (focusedBlockId) => set({ focusedBlockId }),
    requestFocus: (blockId, offset) =>
      set((state) => ({
        focusedBlockId: blockId,
        focusRequest: { blockId, offset, seq: (state.focusRequest?.seq ?? 0) + 1 },
      })),

    setSnapshot: (snapshot) =>
      set((state) => {
        // Blocks and rows that didn't change stay the same objects, so their rows don't render
        // again.
        const blocks = [snapshot.root, ...snapshot.blocks];
        const blocksById = Object.fromEntries(blocks.map((block) => [block.id, unchanged(state.blocksById[block.id], block)]));
        const collapsedBlockIds = pruneCollapsedBlocks(state.collapsedBlockIds, blocksById);
        const previousRows = new Map(state.visibleBlocks.map((row) => [row.id, row]));

        const selected = Object.keys(state.selectedBlockIds);
        const kept = selected.filter((id) => blocksById[id]?.alive !== false && blocksById[id]);
        return {
          blocksById,
          collapsedBlockIds,
          ...(kept.length !== selected.length ? { selectedBlockIds: Object.fromEntries(kept.map((id) => [id, true as const])) } : {}),
          rootId: snapshot.root.id,
          visibleBlocks: flattenVisibleBlocks(snapshot.root.id, blocksById, collapsedBlockIds).map((row) =>
            unchangedRow(previousRows.get(row.id), row),
          ),
        };
      }),

    toggleCollapsed: (blockId) =>
      set((state) => {
        const collapsedBlockIds = { ...state.collapsedBlockIds };
        if (collapsedBlockIds[blockId]) delete collapsedBlockIds[blockId];
        else collapsedBlockIds[blockId] = true;

        return {
          collapsedBlockIds,
          visibleBlocks: state.rootId ? flattenVisibleBlocks(state.rootId, state.blocksById, collapsedBlockIds) : [],
        };
      }),
  }));
}

export const EditorStoreContext = React.createContext<EditorStoreApi | null>(null);

export function useEditorStore<T>(selector: (state: EditorStore) => T): T {
  return useStore(useEditorStoreApi(), selector);
}

export function useEditorStoreApi(): EditorStoreApi {
  const store = React.useContext(EditorStoreContext);
  if (!store) throw new Error("EditorStoreContext is missing");
  return store;
}

function unchanged(previous: StoredBlock | undefined, next: StoredBlock): StoredBlock {
  if (!previous || previous === next) return next;
  return JSON.stringify(previous) === JSON.stringify(next) ? previous : next;
}

function unchangedRow(previous: VisibleBlock | undefined, next: VisibleBlock): VisibleBlock {
  return previous &&
    previous.depth === next.depth &&
    previous.parentId === next.parentId &&
    previous.indexInParent === next.indexInParent &&
    previous.hasChildren === next.hasChildren
    ? previous
    : next;
}

function flattenVisibleBlocks(
  rootId: string,
  blocksById: Record<string, StoredBlock>,
  collapsedBlockIds: Record<string, true>,
): VisibleBlock[] {
  const root = blocksById[rootId];
  if (!root) return [];

  const visible: VisibleBlock[] = [];
  const seen = new Set<string>();

  function visit(parent: StoredBlock, depth: number): void {
    parent.children.forEach((childId, indexInParent) => {
      if (seen.has(childId)) return;
      seen.add(childId);

      const child = blocksById[childId];
      if (!child || !child.alive) return;

      if (isStructuralBlock(child)) {
        if (parent.type === "table" && child.type === "page") return;
        // A child page shows as a link to it, its content on its own; a database shows its views.
        if (child.type === "page" || child.type === "conversation" || child.type === "agent" || child.type === "app") {
          visible.push({ id: child.id, depth, parentId: parent.id, indexInParent, hasChildren: false });
          return;
        }
        visit(child, depth);
        return;
      }

      const hasChildren = child.children.some((id) => {
        const descendant = blocksById[id];
        return descendant?.alive === true && !isStructuralBlock(descendant);
      });
      visible.push({ id: child.id, depth, parentId: parent.id, indexInParent, hasChildren });

      if (!collapsedBlockIds[child.id]) visit(child, depth + 1);
    });
  }

  visit(root, 0);
  return visible;
}

function isStructuralBlock(block: StoredBlock): boolean {
  return block.type === "page" || block.type === "table" || block.type === "conversation" || block.type === "agent" || block.type === "app";
}

function pruneCollapsedBlocks(
  collapsedBlockIds: Record<string, true>,
  blocksById: Record<string, StoredBlock>,
): Record<string, true> {
  return Object.fromEntries(Object.keys(collapsedBlockIds).filter((id) => blocksById[id]).map((id) => [id, true]));
}
