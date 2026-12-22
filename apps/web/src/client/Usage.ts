import { Context, Effect, Layer } from "effect";
import { Api } from "./Api";
import type { ClientError } from "./errors";
import { WorkspaceUsageBreakdown } from "./schema";

const id = encodeURIComponent;

export interface PersonalSpaceLimitsInput {
  maxPersonalSpaceDbBytes?: number | null;
  maxPersonalSpaceFileBytes?: number | null;
}

/** Workspace storage usage breakdown, on-demand reconciliation, and personal space caps (`Backend.Usage`). */
export class Usage extends Context.Service<Usage, {
  get(workspaceId: string): Effect.Effect<WorkspaceUsageBreakdown, ClientError>;
  reconcile(workspaceId: string): Effect.Effect<WorkspaceUsageBreakdown, ClientError>;
  updatePersonalSpaceLimits(workspaceId: string, values: PersonalSpaceLimitsInput): Effect.Effect<WorkspaceUsageBreakdown, ClientError>;
}>()("web/client/Usage") {
  static readonly layer = Layer.effect(
    Usage,
    Effect.gen(function* () {
      const api = yield* Api;
      const base = (workspaceId: string) => `/api/workspaces/${id(workspaceId)}`;

      return Usage.of({
        get: (workspaceId) =>
          api.json("GET", `${base(workspaceId)}/usage`, WorkspaceUsageBreakdown, {
            failure: "Failed to load storage usage",
          }),
        reconcile: (workspaceId) =>
          api.json("POST", `${base(workspaceId)}/usage/reconcile`, WorkspaceUsageBreakdown, {
            failure: "Failed to recalculate storage usage",
          }),
        updatePersonalSpaceLimits: (workspaceId, values) =>
          api.json("PATCH", `${base(workspaceId)}/personal-space-limits`, WorkspaceUsageBreakdown, {
            body: values,
            failure: "Failed to update personal space limits",
          }),
      });
    }),
  );
}
