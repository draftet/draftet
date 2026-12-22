import type { Operation, TextSpan, UUID } from "protocol-js";
import type { StoredBlock } from "./index.js";

/**
 * Commands that change a page's blocks. While the device is offline they're held and later sent as
 * one offline merge per page; everything else (tables, sidebar) is sent as it is.
 */
const PAGE_COMMANDS = new Set<Operation["command"]>([
  "set",
  "update",
  "setParent",
  "listAfter",
  "listBefore",
  "listRemove",
  "insertChildrenAfter",
  "textUpdate",
]);

/**
 * Commands that only arrange or record things: moves, order, deletes, the sidebar. When the server
 * refuses one it's dropped and the device reloads what it touched; nothing written is lost.
 */
const ARRANGING_COMMANDS = new Set<string>([
  "setParent",
  "listAfter",
  "listBefore",
  "listRemove",
  "insertChildrenAfter",
  "sidebarAddPrivatePage",
  "sidebarAddFavorite",
  "sidebarSetLayout",
  "sidebarMoveItem",
  "sidebarRemoveItem",
  "pageOpened",
  "reorderTableRow",
  "moveTableRow",
  "deleteTableRow",
  "reorderTableField",
  "deleteTableField",
  "reorderTableFieldOption",
  "deleteTableFieldOption",
  "reorderTableViewField",
  "setTableViewFieldVisibility",
  "removeTableRelation",
  "deleteTaskSource",
  "removeTaskViewSource",
]);

/** `update` arguments that move or delete a block rather than change what it says. */
const ARRANGING_UPDATE_KEYS = new Set(["parent_id", "parentId", "alive"]);

/** Whether the operations write content (text, properties, cells, new blocks), which a refusal must not lose. */
export function writesContent(operations: Operation[]): boolean {
  return operations.some((operation) => {
    if (operation.command === "update") {
      return Object.keys((operation.args ?? {}) as Record<string, unknown>).some((key) => !ARRANGING_UPDATE_KEYS.has(key));
    }
    return !ARRANGING_COMMANDS.has(operation.command);
  });
}

/** Block types that are pages of their own: their blocks are merged with them, not their parent. */
const PAGE_TYPES = new Set<string>(["page", "table", "conversation", "agent", "app", "table_view"]);

/** A block as the offline merge sends it: what `Backend.Activities.content/1` holds. */
export type BlockContent = {
  type: string;
  alive: boolean;
  parentId: UUID | null;
  children: UUID[];
  properties: Record<string, unknown>;
  textSpans: TextSpan[];
};

export type OfflineMerge = {
  pageId: UUID;
  /** The touched blocks as the device last had them from the server; created ones are left out. */
  base: Record<UUID, BlockContent>;
  /** The touched blocks as the device has them now. */
  result: Record<UUID, BlockContent>;
};

/** The page a block is on: the page itself for a page's own block. */
export function pageIdOf(blocks: StoredBlock[], blockId: UUID): UUID | null {
  const byId = new Map(blocks.map((block) => [block.id, block]));
  const seen = new Set<UUID>();
  for (let block = byId.get(blockId); block && !seen.has(block.id); block = block.parentId ? byId.get(block.parentId) : undefined) {
    if (PAGE_TYPES.has(block.type)) return block.id;
    seen.add(block.id);
  }
  return null;
}

export function splitPageOperations(operations: Operation[]): { page: Operation[]; other: Operation[] } {
  return {
    page: operations.filter((operation) => PAGE_COMMANDS.has(operation.command)),
    other: operations.filter((operation) => !PAGE_COMMANDS.has(operation.command)),
  };
}

export function blockContent(block: StoredBlock): BlockContent {
  return {
    type: block.type,
    alive: block.alive,
    parentId: block.parentId,
    children: block.children,
    properties: Object.fromEntries(Object.entries(block.properties ?? {}).filter(([, value]) => value !== null && value !== undefined)),
    textSpans: block.textSpans,
  };
}

/** The blocks whose content differs between `before` and `after`, created ones included, and the text updates' blocks. */
export function changedBlockIds(before: StoredBlock[], after: StoredBlock[], operations: Operation[]): UUID[] {
  const previous = new Map(before.map((block) => [block.id, block]));
  const changed = new Set<UUID>();
  for (const block of after) {
    // Operations replace the blocks they change, so the others are skipped without comparing.
    const old = previous.get(block.id);
    if (old === block) continue;
    if (!old || JSON.stringify(blockContent(old)) !== JSON.stringify(blockContent(block))) changed.add(block.id);
  }
  for (const operation of operations) {
    if (operation.command === "textUpdate") changed.add(operation.pointer.id);
  }
  return [...changed];
}

/**
 * The offline merges for the touched blocks (`bases`: their content before the device's first
 * unsent change, `null` for blocks it created), one per page, parent pages first.
 *
 * A block belongs to the page it's in; a page's own block (its title) to that page. A page the
 * device created also goes into its parent's merge, without its blocks, so it exists before its
 * own merge runs.
 */
export function offlineMerges(blocks: StoredBlock[], bases: Map<UUID, BlockContent | null>): OfflineMerge[] {
  const byId = new Map(blocks.map((block) => [block.id, block]));
  const merges = new Map<UUID, OfflineMerge>();

  const pageOf = (block: StoredBlock): UUID | null => {
    const seen = new Set<UUID>();
    let parentId = block.parentId;
    while (parentId && !seen.has(parentId)) {
      seen.add(parentId);
      const parent = byId.get(parentId);
      if (!parent) return null;
      if (PAGE_TYPES.has(parent.type)) return parent.id;
      parentId = parent.parentId;
    }
    return null;
  };

  const add = (pageId: UUID, id: UUID, content: BlockContent) => {
    const merge = merges.get(pageId) ?? { pageId, base: {}, result: {} };
    merges.set(pageId, merge);
    merge.result[id] = content;
    const base = bases.get(id);
    if (base) merge.base[id] = base;
  };

  for (const id of bases.keys()) {
    const block = byId.get(id);
    if (!block) continue;
    const content = blockContent(block);
    const parentPage = pageOf(block);

    if (PAGE_TYPES.has(block.type)) {
      add(block.id, id, content);
      if (bases.get(id) === null && parentPage) add(parentPage, id, { ...content, children: [] });
    } else if (parentPage) {
      add(parentPage, id, content);
    }
  }

  const depth = (pageId: UUID): number => {
    const block = byId.get(pageId);
    let count = 0;
    for (let page = block && pageOf(block); page; page = pageOf(byId.get(page)!)) count += 1;
    return count;
  };

  return [...merges.values()].sort((a, b) => depth(a.pageId) - depth(b.pageId));
}
