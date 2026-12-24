type Row = { id: string; depth: number };
type Blocks = Record<string, { type: string } | undefined>;

/**
 * The numbers of a page's numbered items: each one's place among the numbered items right before
 * it at its depth. Deeper rows in between don't end a list; a shallower one, or another block at
 * its depth, does.
 */
export function numberedListPositions(rows: readonly Row[], blocksById: Blocks): Map<string, number> {
  const positions = new Map<string, number>();
  /** The last number at each depth; 0 where no list goes on. */
  const last: number[] = [];
  for (const { id, depth } of rows) {
    last.length = Math.min(last.length, depth + 1);
    const numbered = blocksById[id]?.type === "numbered_list";
    last[depth] = numbered ? (last[depth] ?? 0) + 1 : 0;
    if (numbered) positions.set(id, last[depth]);
  }
  return positions;
}

let latest: { rows: readonly Row[]; blocksById: Blocks; positions: Map<string, number> } | null = null;

/** One item's number. Every numbered row asks on each change of the editor's store, so the numbers are worked out once per change. */
export function numberedListPosition(rows: readonly Row[], blocksById: Blocks, blockId: string): number {
  if (latest?.rows !== rows || latest.blocksById !== blocksById) {
    latest = { rows, blocksById, positions: numberedListPositions(rows, blocksById) };
  }
  return latest.positions.get(blockId) ?? 1;
}
