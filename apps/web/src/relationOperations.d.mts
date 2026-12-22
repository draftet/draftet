import type { Operation } from "protocol-js";

export function buildCreateInverseRelationOperations(args: {
  workspaceId: string;
  sourceTableId: string;
  sourceFieldId: string;
  sourceConfig: Record<string, unknown>;
  targetTableId: string;
  inverseFieldId: string;
  inverseName: string;
  inverseRank: string;
}): Operation[];
