import { Context, Effect, Layer, Schema } from "effect";
import { Api } from "./Api";
import { ServerError, type ClientError } from "./errors";
import {
  Branch,
  BranchMergeResult,
  BranchPreview,
  HistoryBlockWithId,
  HistoryEntry,
  HistorySettings,
  type ConflictChoice,
  type HistoryBlock,
  type HistoryLimits,
} from "./schema";

const id = encodeURIComponent;

/** A page's update list, the page as it was after an update, and restoring it (`Backend.PageHistory`). */
export class History extends Context.Service<History, {
  entries(pageId: string, before?: string): Effect.Effect<{ entries: HistoryEntry[]; hasMore: boolean }, ClientError>;
  pageAt(pageId: string, entryId: string): Effect.Effect<Array<HistoryBlock & { id: string }>, ClientError>;
  /** Writes the page back to how it was after the entry, as a new change; `false` if nothing differed. */
  restore(pageId: string, entryId: string): Effect.Effect<boolean, ClientError>;
  /** How much history the workspace keeps; see `Backend.Workspaces.HistorySettings`. */
  settings(workspaceId: string): Effect.Effect<HistorySettings, ClientError>;
  /** `null` resets a value to the default. */
  updateSettings(workspaceId: string, values: { [key in keyof HistoryLimits]?: number | null }): Effect.Effect<HistorySettings, ClientError>;
}>()("web/client/History") {
  static readonly layer = Layer.effect(
    History,
    Effect.gen(function* () {
      const api = yield* Api;
      const activity = (pageId: string) => `/api/pages/${id(pageId)}/activity`;
      const settingsPath = (workspaceId: string) => `/api/workspaces/${id(workspaceId)}/history-settings`;

      return History.of({
        entries: (pageId, before) =>
          api.json("GET", activity(pageId), Schema.Struct({ entries: Schema.Array(HistoryEntry), hasMore: Schema.Boolean }), {
            query: { before },
            failure: "Failed to load page history",
          }),
        pageAt: (pageId, entryId) =>
          api.json("GET", `${activity(pageId)}/${id(entryId)}/page`, Schema.Struct({ blocks: Schema.Array(HistoryBlockWithId) }), {
            failure: "Failed to load this version",
          }).pipe(Effect.map((answer) => answer.blocks)),
        restore: (pageId, entryId) =>
          api.json("POST", `${activity(pageId)}/${id(entryId)}/restore`, Schema.Struct({ restored: Schema.Boolean }), {
            failure: "Failed to restore this version",
          }).pipe(Effect.map((answer) => answer.restored)),
        settings: (workspaceId) => api.json("GET", settingsPath(workspaceId), HistorySettings, { failure: "Failed to load history settings" }),
        updateSettings: (workspaceId, values) =>
          api.json("PATCH", settingsPath(workspaceId), HistorySettings, { body: values, failure: "Failed to save history settings" }),
      });
    }),
  );
}

/** Copies of a page edited on their own and merged back; see `Backend.Branches`. */
export class Branches extends Context.Service<Branches, {
  /** The page's open branches, and the branch the page is a copy of, if it is one. */
  list(pageId: string): Effect.Effect<{ branches: Branch[]; branch: Branch | null }, ClientError>;
  create(pageId: string, name: string): Effect.Effect<Branch, ClientError>;
  /**
   * What merging or updating would do with these resolutions, without doing it: the merged page,
   * the conflicts left, and the changes to the page written to (in the original's block ids).
   */
  preview(branchId: string, action: "merge" | "update", resolutions?: ConflictChoice[]): Effect.Effect<BranchPreview, ClientError>;
  /** Merges the branch into the original page, if both pages are still as at the preview `version`. */
  merge(branchId: string, resolutions: ConflictChoice[], version: string): Effect.Effect<BranchMergeResult, ClientError>;
  /** Brings the original page's changes into the branch, if both pages are still as at the preview `version`. */
  update(branchId: string, resolutions: ConflictChoice[], version: string): Effect.Effect<BranchMergeResult, ClientError>;
  close(branchId: string): Effect.Effect<void, ClientError>;
}>()("web/client/Branches") {
  static readonly layer = Layer.effect(
    Branches,
    Effect.gen(function* () {
      const api = yield* Api;

      const action = (branchId: string, name: "merge" | "update", resolutions: ConflictChoice[], version: string, failure: string) =>
        api.json("POST", `/api/branches/${id(branchId)}/${name}`, BranchMergeResult, { body: { resolutions, version }, failure }).pipe(
          Effect.catchIf(
            (err) => err instanceof ServerError && err.status === 409 && err.code === "stale",
            () => Effect.succeed({ status: "stale" as const }),
          ),
        );

      return Branches.of({
        list: (pageId) =>
          api.json("GET", `/api/pages/${id(pageId)}/branches`, Schema.Struct({ branches: Schema.Array(Branch), branch: Schema.NullOr(Branch) }), {
            failure: "Failed to load branches",
          }),
        create: (pageId, name) =>
          api.json("POST", `/api/pages/${id(pageId)}/branches`, Schema.Struct({ branch: Branch }), { body: { name }, failure: "Failed to create the branch" }).pipe(
            Effect.map((answer) => answer.branch),
          ),
        preview: (branchId, action, resolutions = []) =>
          api.json("POST", `/api/branches/${id(branchId)}/preview`, BranchPreview, { body: { action, resolutions }, failure: "Failed to preview the merge" }),
        merge: (branchId, resolutions, version) => action(branchId, "merge", resolutions, version, "Failed to merge the branch"),
        update: (branchId, resolutions, version) => action(branchId, "update", resolutions, version, "Failed to update the branch"),
        close: (branchId) => api.send("POST", `/api/branches/${id(branchId)}/close`, { failure: "Failed to close the branch" }),
      });
    }),
  );
}
