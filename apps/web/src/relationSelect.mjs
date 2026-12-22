export function shouldShowEmptyRelationOption(cardinality) {
  return cardinality === "one";
}

export function relationSelectValue(cardinality, selectedTargetIds) {
  return cardinality === "one" ? selectedTargetIds[0] ?? "" : selectedTargetIds;
}

export function relationTargetIdsFromSelection(selectedValues) {
  return selectedValues.filter((value) => value !== "");
}
