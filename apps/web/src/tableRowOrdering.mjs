export function beforeRowIdForDrop(rowIds, draggedRowId, targetRowId, position) {
  if (draggedRowId === targetRowId) return undefined;
  const remaining = rowIds.filter((id) => id !== draggedRowId);
  const targetIndex = remaining.indexOf(targetRowId);
  if (targetIndex < 0) return undefined;
  const insertionIndex = position === "after" ? targetIndex + 1 : targetIndex;
  return remaining[insertionIndex] ?? null;
}
