export function buildCreateInverseRelationOperations({
  workspaceId,
  sourceTableId,
  sourceFieldId,
  sourceConfig,
  targetTableId,
  inverseFieldId,
  inverseName,
  inverseRank,
}) {
  return [
    {
      command: "createTableField",
      pointer: { table: "table_field", id: inverseFieldId, workspaceId },
      path: [],
      args: {
        tableId: targetTableId,
        name: inverseName,
        type: "relation",
        rank: inverseRank,
        config: { targetTableId: sourceTableId, cardinality: "many" },
      },
    },
    {
      command: "updateTableField",
      pointer: { table: "table_field", id: sourceFieldId, workspaceId },
      path: [],
      args: {
        tableId: sourceTableId,
        config: { ...sourceConfig, targetTableId, twoWayFieldId: inverseFieldId },
      },
    },
  ];
}
