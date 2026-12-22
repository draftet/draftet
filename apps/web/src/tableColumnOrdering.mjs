export function beforeFieldIdForDrop(fieldIds, draggedFieldId, targetFieldId, position) {
  if (draggedFieldId === targetFieldId) return undefined;
  const remaining = fieldIds.filter((id) => id !== draggedFieldId);
  const targetIndex = remaining.indexOf(targetFieldId);
  if (targetIndex < 0) return undefined;
  const insertionIndex = position === "after" ? targetIndex + 1 : targetIndex;
  return remaining[insertionIndex] ?? null;
}
