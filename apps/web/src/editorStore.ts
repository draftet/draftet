import type { LocalSnapshot, StoredBlock } from "db-js";
import React from "react";
import { useStore } from "zustand";
import { createStore, type StoreApi } from "zustand/vanilla";
import type { PagePeer } from "./services";
import { FIRST_ROWS, moreRows, rowsWithFocus } from "./shownRows.mjs";

export type VisibleBlock = {
  id: string;
  depth: number;
  parentId: string | null;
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
  /** How many of `visibleBlocks` are rendered: a long page opens with its first and adds the rest. */
  shownRows: number;
  showMoreRows(): void;
  /** The other tabs on the page, by the block their cursor is in. */
  peersByBlock: Record<string, PagePeer[]>;
  setPeers(peers: PagePeer[]): void;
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
    shownRows: FIRST_ROWS,
    peersByBlock: {},

    setPeers: (peers) =>
      set((state) => {
        const peersByBlock: Record<string, PagePeer[]> = {};
        for (const peer of peers) if (peer.blockId) (peersByBlock[peer.blockId] ??= []).push(peer);
        // A cursor moving renders only the blocks it is in, was in or moved within.
        for (const [blockId, next] of Object.entries(peersByBlock)) {
          const previous = state.peersByBlock[blockId];
          if (previous && JSON.stringify(previous) === JSON.stringify(next)) peersByBlock[blockId] = previous;
        }
        return { peersByBlock };
      }),
    setDraggedBlocks: (draggedBlockIds) => set({ draggedBlockIds }),
    setSelectedBlocks: (blockIds) =>
      set((state) => {
        const current = Object.keys(state.selectedBlockIds);
        // Unchanged: the same object, so nothing renders again.
        if (current.length === blockIds.length && blockIds.every((id) => state.selectedBlockIds[id])) return {};
        return { selectedBlockIds: Object.fromEntries(blockIds.map((id) => [id, true as const])) };
      }),
    showMoreRows: () => set((state) => ({ shownRows: moreRows(state.shownRows, state.visibleBlocks.length) })),
    setFocusedBlock: (focusedBlockId) =>
      set((state) => ({ focusedBlockId, shownRows: rowsWithFocus(state.shownRows, state.visibleBlocks, focusedBlockId) })),
    requestFocus: (blockId, offset) =>
      set((state) => ({
        focusedBlockId: blockId,
        focusRequest: { blockId, offset, seq: (state.focusRequest?.seq ?? 0) + 1 },
        shownRows: rowsWithFocus(state.shownRows, state.visibleBlocks, blockId),
      })),

    setSnapshot: (snapshot) =>
      set((state) => {
        // Blocks and rows that didn't change stay the same objects, so their rows don't render
        // again.
        const blocks = [snapshot.root, ...snapshot.blocks];
        const blocksById = Object.fromEntries(blocks.map((block) => [block.id, unchanged(state.blocksById[block.id], block)]));
        const collapsedBlockIds = pruneCollapsedBlocks(state.collapsedBlockIds, blocksById);

        const selected = Object.keys(state.selectedBlockIds);
        const visibleBlocks = visibleRows(state, snapshot.root.id, blocksById, collapsedBlockIds);
        // Another page, or this one's content only came now: from the first rows again.
        const opened = state.rootId !== snapshot.root.id || state.visibleBlocks.length === 0;
        const kept = selected.filter((id) => blocksById[id]?.alive !== false && blocksById[id]);
        return {
          blocksById,
          collapsedBlockIds,
          ...(kept.length !== selected.length ? { selectedBlockIds: Object.fromEntries(kept.map((id) => [id, true as const])) } : {}),
          rootId: snapshot.root.id,
          visibleBlocks,
          shownRows: rowsWithFocus(opened ? FIRST_ROWS : state.shownRows, visibleBlocks, state.focusedBlockId),
        };
      }),

    toggleCollapsed: (blockId) =>
      set((state) => {
        const collapsedBlockIds = { ...state.collapsedBlockIds };
        if (collapsedBlockIds[blockId]) delete collapsedBlockIds[blockId];
        else collapsedBlockIds[blockId] = true;

        return {
          collapsedBlockIds,
          ...(state.rootId ? { visibleBlocks: visibleRows(state, state.rootId, state.blocksById, collapsedBlockIds) } : {}),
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

/** The rows to show; ones that didn't change stay the same objects, so they don't render again. */
function visibleRows(
  state: EditorStore,
  rootId: string,
  blocksById: Record<string, StoredBlock>,
  collapsedBlockIds: Record<string, true>,
): VisibleBlock[] {
  const previousRows = new Map(state.visibleBlocks.map((row) => [row.id, row]));
  return flattenVisibleBlocks(rootId, blocksById, collapsedBlockIds).map((row) => unchangedRow(previousRows.get(row.id), row));
}

function unchangedRow(previous: VisibleBlock | undefined, next: VisibleBlock): VisibleBlock {
  return previous &&
    previous.depth === next.depth &&
    previous.parentId === next.parentId &&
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
    parent.children.forEach((childId) => {
      if (seen.has(childId)) return;
      seen.add(childId);

      const child = blocksById[childId];
      if (!child || !child.alive) return;

      if (isStructuralBlock(child)) {
        if (parent.type === "table" && child.type === "page") return;
        // A child page shows as a link to it, its content on its own; a database shows its views.
        if (child.type === "page" || child.type === "conversation" || child.type === "agent" || child.type === "app") {
          visible.push({ id: child.id, depth, parentId: parent.id, hasChildren: false });
          return;
        }
        visit(child, depth);
        return;
      }

      const hasChildren = child.children.some((id) => {
        const descendant = blocksById[id];
        return descendant?.alive === true && !isStructuralBlock(descendant);
      });
      visible.push({ id: child.id, depth, parentId: parent.id, hasChildren });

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
