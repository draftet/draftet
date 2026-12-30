/** Rows shown at once when a page opens: more than fit on a tall screen. */
export const FIRST_ROWS = 100;
/** Rows added at a time after that, few enough that typing and scrolling stay smooth between them. */
const MORE_ROWS = 150;

/** How many rows to show after `count`; `Infinity` once that's all, so rows added later show at once. */
export function moreRows(count, total) {
  const next = count + MORE_ROWS;
  return next >= total ? Infinity : next;
}

/** `count`, or as many rows as it takes to show the one with the focus. */
export function rowsWithFocus(count, rows, focusedBlockId) {
  if (focusedBlockId === null || rows.length <= count) return count;
  return Math.max(count, rows.findIndex((row) => row.id === focusedBlockId) + 1);
}
