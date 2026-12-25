import type { ChangeLabels, LocalSnapshot } from "db-js";
import { Context, Effect, Layer, Schema, type Scope } from "effect";
import type { Operation } from "protocol-js";
import { buildCreateInverseRelationOperations } from "../relationOperations.mjs";
import { ownEdits } from "../ownEdits";
import { securedFilter } from "../tableQuery.mjs";
import { Access, type AccessRequirement } from "./Access";
import { Api } from "./Api";
import { AppState } from "./AppState";
import { errorMessage, isConnectionError, ServerError, type ClientError, type LocalDbError } from "./errors";
import { LocalDb } from "./LocalDb";
import { Realtime } from "./Realtime";
import {
  RowPropertiesResponse,
  TableCatalog,
  TableGroupsResponse,
  TableMetadataResponse,
  TableRowsResponse,
  TableStructure,
  UsableViews,
  ViewIndexStatus,
  ViewState,
  type AvailableTable,
  type IndexSpec,
  type UsableView,
  type TableCellValue,
  type TableField,
  type TableFilter,
  type TableGroupsRequest,
  type TableOrder,
  type TableQueryRequest,
  type TableRow,
  type TableSyncResponse,
} from "./schema";
import { Sync } from "./Sync";
import { TableSync } from "./TableSync";

type UserFieldType = Exclude<TableField["type"], "title" | "created_time" | "created_by" | "last_edited_time" | "unique_id">;
type OptionGroup = "to_do" | "in_progress" | "complete";
type Write = Effect.Effect<void, ClientError>;
type CellInput = string | number | boolean | string[] | null;
type CellEdit = {
  rowId: string;
  fieldId: string;
  value: CellInput;
  /**
   * What the person saw in the cell when they started the edit. If someone else changed it
   * meanwhile, theirs stays and this edit is kept as a conflict; without it, the edit is written
   * whatever the cell holds (a row just created).
   */
  base?: unknown;
  /** The conflict the edit resolves (`Unsent`). */
  conflictId?: string;
};

/** Tables and their views: rows from the table's copy on this device once it's complete, else from the server. */
/**
 * A live query (`Backend.LiveQueries.subscribe/5`): a page of at most 200 rows, from `cursor`.
 * With `pin`, the page keeps the range its first result covered (`endCursor`), as Convex's
 * paginated queries do.
 */
export const AppUserGroup = Schema.Struct({
  id: Schema.String,
  name: Schema.String,
});
export type AppUserGroup = typeof AppUserGroup.Type;

/** What a page or embed showing an app needs (`Backend.Apps.describe/3`). */
export const AppDescription = Schema.Struct({
  id: Schema.String,
  name: Schema.String,
  ui: Schema.Record(Schema.String, Schema.String),
  entries: Schema.Array(Schema.String),
  canEdit: Schema.Boolean,
  canManage: Schema.Boolean,
  canEmbed: Schema.optional(Schema.Boolean),
  allowExternalImages: Schema.optional(Schema.Boolean),
  groups: Schema.Array(AppUserGroup),
});
export type AppDescription = typeof AppDescription.Type;

export type AppNetworkMode = "off" | "allowlist" | "unrestricted";

export type AppSettings = {
  networkMode: AppNetworkMode;
  allowedOrigins: string[];
  allowExternalImages: boolean;
  deploymentRetentionCount?: number | null;
};

export type AppSchema = {
  appId: string;
  name: string;
  appUserId: string;
  uiEntries: string[];
  tables: Array<{
    alias: string;
    tableId: string;
    name: string;
    owned: boolean;
    ownerKind?: "app" | "workspace";
    ownerAppId?: string | null;
    pagesEnabled?: boolean;
    hasReadAccess: boolean;
    hasWriteAccess: boolean;
    schemaHash?: string | null;
    fields: Array<{
      id: string;
      name: string;
      type: string;
      options: Array<{ id: string; name: string; color: string }>;
    }>;
    indexes: Array<{
      id: string;
      name: string;
      building: boolean;
      fields: Array<{ fieldId: string; fieldName?: string | null; direction: "asc" | "desc" }>;
    }>;
  }>;
  functions: Array<{ name: string; kind: "query" | "mutation" | "action"; visibility?: "public" | "app" | "internal" }>;
};

export type AppDeployment = {
  id: string;
  version: number;
  source: string;
  note: string | null;
  status?: "pending" | "active" | "failed" | "superseded";
  error?: string | null;
  pendingIndexCount?: number;
  activatedAt?: string | null;
  deployedBy: { id: string; name: string } | null;
  uiEntries: string[];
  functionCount: number;
  byteSize?: number;
  insertedAt: string;
};

export type AppKey = {
  id: string;
  name: string;
  kind: "deploy" | "server";
  tokenPrefix: string;
  asUserId: string | null;
  lastUsedAt: string | null;
  insertedAt: string;
};

export type AppOAuthClient = {
  id: string;
  appId: string;
  name: string;
  redirectUris: string[];
  insertedAt: string;
};

export type AppOAuthGrant = {
  id: string;
  clientId: string;
  clientName: string | null;
  user: { id: string; name: string; email: string } | null;
  lastUsedAt: string | null;
  insertedAt: string;
};

export type AppOAuthConsentClient = {
  id: string;
  name: string;
  appId: string;
  appName: string;
};

export type AppSharedTable = {
  tableId: string;
  name: string;
  parentName: string;
  ownerKind: "app" | "workspace";
  hasReadAccess: boolean;
  hasWriteAccess: boolean;
};

export type AppShareableTable = {
  tableId: string;
  name: string;
  parentName: string;
  parentId: string | null;
  ownedByOtherApp: boolean;
  hasReadAccess: boolean;
  hasAppAccess: boolean;
  canGrantAccess: boolean;
};

export type AppDashboard = {
  id: string;
  name: string;
  ui: Record<string, string>;
  entries: string[];
  canEdit: boolean;
  canManage: boolean;
  canEditApp: boolean;
  canManageApp: boolean;
  groups: AppUserGroup[];
  settings?: AppSettings;
  schema: AppSchema;
  sharedTables?: AppSharedTable[];
  deployments: AppDeployment[];
  keys: AppKey[];
  oauthClients?: AppOAuthClient[];
  oauthGrants?: AppOAuthGrant[];
};

export type AppRunResult = {
  status: "ok" | "error";
  result?: unknown;
  error?: string;
  durationMs: number;
};

export type CliDeviceCodeInfo = {
  request: {
    userCode: string;
    label: string;
    status: string;
    expiresAt: string;
  };
  workspace: { id: string; name: string; slug: string };
  user: { id: string; name: string; email: string };
  canManageApps: boolean;
};

export type CliToken = {
  id: string;
  label: string;
  prefix: string;
  lastUsedAt: string | null;
  insertedAt: string;
};

const AppList = Schema.Struct({ apps: Schema.Array(Schema.Struct({ id: Schema.String, name: Schema.String })) });

export type LiveTableQuery = {
  tableId: string;
  viewId?: string;
  filter?: TableFilter | null;
  orderBy?: TableOrder[];
  limit: number;
  cursor?: string;
  endCursor?: string;
  openEnd?: boolean;
  pin?: boolean;
};

export class Tables extends Context.Service<Tables, {
  syncRowProperties(pageId: string, parentId: string | null): Effect.Effect<TableSyncResponse | null, ClientError>;
  /** The table with the first rows of the view. */
  /**
   * A table's rows as a view shows them: by its own filter and order, or by `query` (a reader's
   * filter, its locked one included, and order).
   */
  syncTable(
    tableId: string,
    viewId?: string,
    windowSize?: number,
    offset?: number,
    query?: ViewQuery,
  ): Effect.Effect<TableSyncResponse, ClientError>;
  /**
   * Rows `offset` to `offset + limit` of a view on the table's copy, in the shape of a row query;
   * `null` when there's no complete copy.
   */
  localTableWindow(
    tableId: string,
    viewId: string | null,
    viewQuery: TableMetadataResponse["viewQuery"],
    actorId: string,
    offset: number,
    limit: number,
  ): Effect.Effect<(TableRowsResponse & { local: { total: number; offset: number } }) | null, LocalDbError>;
  /** Titles of rows of `tableId`: from its copy on this device, else from `known` (loaded rows). */
  rowTitles(tableId: string, rowIds: string[], known?: TableSyncResponse): Effect.Effect<Record<string, string>, LocalDbError>;
  /** Rows of `tableId` whose title contains `text`: from its copy, else asked from the server. */
  searchRows(tableId: string, text: string, fields: TableField[], limit?: number): Effect.Effect<Array<{ id: string; title: string }>, ClientError>;
  queryRows(tableId: string, request: TableQueryRequest): Effect.Effect<TableRowsResponse, ClientError>;
  queryGroups(tableId: string, request: TableGroupsRequest): Effect.Effect<TableGroupsResponse, ClientError>;
  loadMore(table: TableSyncResponse): Effect.Effect<TableSyncResponse, ClientError>;
  refreshRows(table: TableSyncResponse, rowIds: string[]): Effect.Effect<TableSyncResponse, ClientError>;
  /**
   * The view's loaded rows of a table the device doesn't keep, live (`Backend.LiveQueries`) until
   * the scope closes: `onRows` gets them again whenever a write may have changed them.
   */
  liveRows(table: TableSyncResponse, onRows: (rows: TableRowsResponse) => void, onFailed: (reason: string) => void): Effect.Effect<void, never, Scope.Scope>;
  /** A query of a table's rows, live until the scope closes (as `liveRows`). */
  liveQuery(query: LiveTableQuery, onRows: (rows: TableRowsResponse) => void, onFailed: (reason: string) => void): Effect.Effect<void, never, Scope.Scope>;
  /** A grouped query of a table's rows, live until the scope closes (`Backend.LiveQueries`). */
  liveGroups(tableId: string, request: TableGroupsRequest, onGroups: (groups: TableGroupsResponse) => void, onFailed: (reason: string) => void): Effect.Effect<void, never, Scope.Scope>;
  /**
   * The query `name` of an app's functions (`Backend.Functions`) with `args`, live until the
   * scope closes: `onResult` gets what it returns whenever a write may have changed it.
   */
  liveFunction(appId: string, name: string, args: unknown, onResult: (result: unknown) => void, onFailed: (reason: string) => void, embedBlockId?: string): Effect.Effect<void, never, Scope.Scope>;
  /** What a page or embed showing the app needs: its name, named UI entries, and permissions. */
  describeApp(appId: string, embedBlockId?: string): Effect.Effect<AppDescription, ClientError>;
  /** Full Convex-style dashboard state (`BackendWeb.AppController.show/2`). */
  appDashboard(appId: string): Effect.Effect<AppDashboard, ClientError>;
  /** Update an app's network policy and external image settings. */
  appUpdateSettings(appId: string, body: Partial<AppSettings>): Effect.Effect<AppSettings, ClientError>;
  /** Workspace tables the current editor can share with this app. */
  appShareableTables(appId: string): Effect.Effect<readonly AppShareableTable[], ClientError>;
  /** Grant the app service user read or write access to a workspace table. */
  appGrantTableAccess(appId: string, tableId: string, access?: "read" | "write"): Effect.Effect<AppSchema, ClientError>;
  /** Execute a query, mutation, or action from the Dashboard Function Runner. */
  appRunFunction(appId: string, body: { name: string; kind: "query" | "mutation" | "action"; args: unknown }): Effect.Effect<AppRunResult, ClientError>;
  /** Create a deploy or full-access server key; returns `{ key, token }` once. */
  appCreateKey(appId: string, body: { name: string; kind: "deploy" | "server" }): Effect.Effect<{ key: AppKey; token: string }, ClientError>;
  /** Revoke an app key. */
  appRevokeKey(appId: string, keyId: string): Effect.Effect<void, ClientError>;
  /** Create an OAuth client with allowed redirect URIs for external frontends. */
  appCreateOAuthClient(appId: string, body: { name: string; redirectUris: string[] }): Effect.Effect<AppOAuthClient, ClientError>;
  /** Update an OAuth client's name or allowed redirect URIs. */
  appUpdateOAuthClient(appId: string, clientId: string, body: { name?: string; redirectUris?: string[] }): Effect.Effect<AppOAuthClient, ClientError>;
  /** Delete an OAuth client and revoke all its grants. */
  appDeleteOAuthClient(appId: string, clientId: string): Effect.Effect<void, ClientError>;
  /** Revoke a user's OAuth grant for this app. */
  appRevokeOAuthGrant(appId: string, grantId: string): Effect.Effect<void, ClientError>;
  /** Look up an App OAuth client + app name for `/oauth/app/authorize`. */
  appOAuthClient(clientId: string, redirectUri: string): Effect.Effect<AppOAuthConsentClient, ClientError>;
  /** Approve an App OAuth authorization request as the signed-in user; returns `{ redirectTo }`. */
  appOAuthAuthorize(body: {
    client_id: string;
    redirect_uri: string;
    code_challenge: string;
    code_challenge_method: string;
    state?: string;
  }): Effect.Effect<string, ClientError>;
  /** Roll back an app to a previous deployment. */
  appRollback(appId: string, deploymentId: string): Effect.Effect<AppSchema, ClientError>;
  appDeleteDeployment(appId: string, deploymentId: string): Effect.Effect<void, ClientError>;
  /** Look up a pending CLI device login code for `/cli/auth`. */
  cliDeviceCode(userCode: string): Effect.Effect<CliDeviceCodeInfo, ClientError>;
  /** Approve a pending CLI device login code as the signed-in user. */
  cliApproveDeviceCode(userCode: string): Effect.Effect<void, ClientError>;
  /** Deny a pending CLI device login code. */
  cliDenyDeviceCode(userCode: string): Effect.Effect<void, ClientError>;
  /** List active CLI login sessions for the signed-in user in this workspace. */
  cliListTokens(): Effect.Effect<readonly CliToken[], ClientError>;
  /** Revoke a CLI login session. */
  cliRevokeToken(tokenId: string): Effect.Effect<void, ClientError>;
  /** The apps one may use, to show on a page. */
  listApps(): Effect.Effect<readonly { id: string; name: string }[], ClientError>;
  /** The fields of a table as `viewId` shows it, read through the view. */
  viewFields(tableId: string, viewId: string): Effect.Effect<readonly TableField[], ClientError>;
  createRow(data: LocalSnapshot, tableId: string): Effect.Effect<string, ClientError>;
  duplicateRow(data: LocalSnapshot, tableId: string, sourceRowId: string, beforeRowId?: string | null): Write;
  duplicateRows(data: LocalSnapshot, tableId: string, sourceRowIds: string[]): Write;
  deleteRow(data: LocalSnapshot, tableId: string, rowId: string): Write;
  deleteRows(data: LocalSnapshot, tableId: string, rowIds: string[]): Write;
  restoreRow(data: LocalSnapshot, tableId: string, rowId: string, beforeRowId?: string | null): Write;
  reorderRow(data: LocalSnapshot, tableId: string, viewId: string, rowId: string, beforeRowId?: string | null): Write;
  moveRow(data: LocalSnapshot, sourceTableId: string, targetTableId: string, rowId: string, beforeRowId?: string | null): Write;
  createField(data: LocalSnapshot, tableId: string, type: UserFieldType, name: string, config: Record<string, unknown>): Write;
  updateField(data: LocalSnapshot, tableId: string, fieldId: string, args: Partial<{ name: string; config: Record<string, unknown> }>): Write;
  createInverseRelation(
    data: LocalSnapshot,
    sourceTableId: string,
    sourceFieldId: string,
    sourceConfig: Record<string, unknown>,
    targetTableId: string,
    inverseName: string,
  ): Effect.Effect<string, ClientError>;
  deleteField(data: LocalSnapshot, tableId: string, fieldId: string): Write;
  reorderField(data: LocalSnapshot, tableId: string, fieldId: string, beforeFieldId?: string | null): Write;
  convertField(data: LocalSnapshot, tableId: string, fieldId: string, type: UserFieldType, config?: Record<string, unknown>): Write;
  createFieldOption(data: LocalSnapshot, tableId: string, fieldId: string, name: string, color?: string, group?: OptionGroup): Write;
  updateFieldOption(
    data: LocalSnapshot,
    tableId: string,
    fieldId: string,
    optionId: string,
    args: Partial<{ name: string; color: string; group: OptionGroup }>,
  ): Write;
  deleteFieldOption(data: LocalSnapshot, tableId: string, fieldId: string, optionId: string): Write;
  reorderFieldOption(data: LocalSnapshot, tableId: string, fieldId: string, optionId: string, beforeOptionId?: string | null): Write;
  setCell(
    data: LocalSnapshot,
    tableId: string,
    rowId: string,
    fieldId: string,
    value: CellInput,
    options?: { local?: boolean; required?: AccessRequirement[] } & Pick<CellEdit, "base" | "conflictId">,
  ): Write;
  setCells(
    data: LocalSnapshot,
    tableId: string,
    edits: CellEdit[],
    options?: { local?: boolean },
  ): Write;
  setRelation(
    data: LocalSnapshot,
    tableId: string,
    rowId: string,
    fieldId: string,
    previousTargetIds: string[],
    nextTargetIds: string[],
    options?: { local?: boolean },
  ): Write;
  /** Sets a view's properties, its filter and sort among them; only who can edit its table may. */
  /** The views the user can place in a database view block. */
  usableViews(workspaceId: string): Effect.Effect<readonly UsableView[], ClientError>;
  /** Tables the user can access in the workspace. */
  tableCatalog(workspaceId: string): Effect.Effect<readonly AvailableTable[], ClientError>;
  /** A table's fields and indexes, and its views with the index each uses. */
  tableStructure(workspaceId: string, tableId: string): Effect.Effect<TableStructure, ClientError>;
  /** Enables or disables backing row pages on a table (disabling permanently deletes existing row pages). */
  setPagesEnabled(workspaceId: string, tableId: string, pagesEnabled: boolean): Effect.Effect<TableStructure["table"], ClientError>;
  /** Adds an index to a table: equality fields, then the sort field. */
  createIndex(workspaceId: string, tableId: string, index: IndexSpec): Effect.Effect<void, ClientError>;
  deleteIndex(workspaceId: string, tableId: string, indexId: string): Effect.Effect<void, ClientError>;
  /** Which index serves a view read with `query` (its own filter and sort without), and why each does or doesn't. */
  indexCheck(workspaceId: string, tableId: string, viewId: string, query?: ViewQuery): Effect.Effect<ViewIndexStatus, ClientError>;
  /** Whether a database view block can show the view, or why not. */
  viewState(workspaceId: string, viewId: string): Effect.Effect<ViewState, ClientError>;
  setViewQuery(data: LocalSnapshot, viewId: string, properties: Record<string, unknown>): Write;
  setFieldVisibility(data: LocalSnapshot, viewId: string, tableId: string, fieldId: string, visible: boolean): Write;
  reorderViewField(data: LocalSnapshot, viewId: string, tableId: string, fieldId: string, beforeFieldId?: string | null): Write;
  /** Submits table operations and sends them right away. */
  /** Submits table operations; `required`: the capabilities they take (`Backend.Authz`), the page's editing without. */
  submit(data: LocalSnapshot, operations: Operation[], required?: AccessRequirement[]): Write;
  /**
   * Submits, and once the server took it, completes when this tab's live queries show it
   * (`Realtime.syncLiveQueries`), as a Convex mutation resolves once its query results reflect
   * it. Held offline, it completes at once.
   */
  submitSynced(data: LocalSnapshot, operations: Operation[], required?: AccessRequirement[]): Write;
  /**
   * The tables of views, as the device keeps them, with the user's capabilities on the views and
   * tables loaded (`Access.load`): offline too.
   */
  viewTables(workspaceId: string, viewIds: string[]): Effect.Effect<Record<string, string>, ClientError>;
}>()("web/client/Tables") {
  static readonly layer = Layer.effect(
    Tables,
    Effect.gen(function* () {
      const { app, tables } = yield* AppState;
      const access = yield* Access;
      const api = yield* Api;
      const localDb = yield* LocalDb;
      const realtime = yield* Realtime;
      const sync = yield* Sync;
      const tableSync = yield* TableSync;

      const catalogCache = new Map<string, { expiresAt: number; tables: Effect.Effect<AvailableTable[], ClientError> }>();

      const loadTableCatalog = (workspaceId: string): Effect.Effect<AvailableTable[], ClientError> =>
        Effect.gen(function* () {
          const now = Date.now();
          const cached = catalogCache.get(workspaceId);
          if (cached && cached.expiresAt > now) return yield* cached.tables;

          // Saved on the device, for when the server can't be reached.
          const load = yield* Effect.cached(
            api.json("GET", `/api/workspaces/${workspaceId}/table-catalog`, TableCatalog, { failure: "Failed to load table catalog" }).pipe(
              Effect.tap((payload) => localDb.saveTableCatalog(workspaceId, payload.tables).pipe(Effect.ignore, Effect.forkDetach)),
              Effect.map((payload) => payload.tables),
              Effect.catch((error) =>
                Effect.gen(function* () {
                  catalogCache.delete(workspaceId);
                  const saved = isConnectionError(error) ? yield* localDb.tableCatalog(workspaceId) : null;
                  if (saved) return saved as AvailableTable[];
                  return yield* Effect.fail(error);
                }),
              ),
            ),
          );
          catalogCache.set(workspaceId, { expiresAt: now + 30_000, tables: load });
          return yield* load;
        });

      const catalogOf = (workspaceId: string | null) => (workspaceId ? loadTableCatalog(workspaceId) : Effect.succeed([]));

      const queryRows = (tableId: string, request: TableQueryRequest) =>
        Effect.gen(function* () {
          const state = app.getState();
          const { actorId, workspaceId } = state.auth;
          const generation = state.authorization.generation;
          const isLocalCursor = !request.cursor || request.cursor.startsWith("local:");
          if (actorId && isLocalCursor && (yield* localDb.tableSyncState(tableId))?.complete) {
            const meta = yield* localDb.keptViewMetadata(tableId, request.viewId ?? null);
            const offset = request.cursor ? Number(request.cursor.slice(6)) : 0;
            const limit = request.limit ?? 50;
            const filter = request.filter && Object.keys(request.filter).length > 0 ? (request.filter as TableFilter) : null;
            const secured = securedFilter(filter, (meta?.viewQuery.securityFilter as TableFilter | null | undefined) ?? null, actorId);
            const window = yield* localDb.queryTableView(
              tableId,
              { filter: secured, orderBy: (request.orderBy ?? []) as TableOrder[], viewId: request.viewId ?? null },
              offset,
              limit,
            );
            if (window) {
              const nextOffset = offset + window.rows.length;
              const hasMore = nextOffset < window.total;
              return {
                tableId,
                viewId: request.viewId ?? null,
                syncedAt: new Date().toISOString(),
                actors: window.people,
                people: window.people.map((person) => ({ ...person, active: true })),
                rows: window.rows as unknown as TableRow[],
                values: window.values as unknown as TableCellValue[],
                page: { limit, hasMore, nextCursor: hasMore ? `local:${nextOffset}` : null },
                query: { filter, orderBy: (request.orderBy ?? []) as TableOrder[] },
              } as TableRowsResponse;
            }
          }
          const rows = yield* api.json("POST", `/api/tables/${tableId}/query`, TableRowsResponse, { body: request, failure: "Failed to query table rows" });
          if (actorId && workspaceId) yield* access.applyResponse(rows, workspaceId, actorId, generation);
          return rows as TableRowsResponse;
        });

      const queryGroups = (tableId: string, request: TableGroupsRequest) =>
        Effect.gen(function* () {
          const state = app.getState();
          const { actorId, workspaceId } = state.auth;
          const generation = state.authorization.generation;
          if (actorId && (yield* localDb.tableSyncState(tableId))?.complete) {
            const meta = yield* localDb.keptViewMetadata(tableId, request.viewId ?? null);
            const filter = request.filter && Object.keys(request.filter).length > 0 ? (request.filter as TableFilter) : null;
            const secured = securedFilter(filter, (meta?.viewQuery.securityFilter as TableFilter | null | undefined) ?? null, actorId);
            const localGroups = yield* localDb.queryTableGroups(tableId, {
              ...request,
              filter: secured,
              orderBy: (request.orderBy ?? []) as TableOrder[],
            });
            if (localGroups) {
              return {
                ...localGroups,
                actors: localGroups.people.map((person) => ({ id: person.id, name: person.name ?? "", email: person.email ?? "" })),
                people: localGroups.people.map((person) => ({ ...person, name: person.name ?? "", email: person.email ?? "", active: true })),
              } as unknown as TableGroupsResponse;
            }
          }
          const payload = yield* api.json("POST", `/api/tables/${tableId}/groups`, TableGroupsResponse, {
            body: request,
            failure: "Failed to query table groups",
          });
          if (actorId && workspaceId) yield* access.applyResponse(payload, workspaceId, actorId, generation);
          return payload as TableGroupsResponse;
        });

      const liveFunction = (
        appId: string,
        name: string,
        args: unknown,
        onResult: (result: unknown) => void,
        onFailed: (reason: string) => void,
        embedBlockId?: string,
      ) =>
        realtime.liveQuery(
          `fn:${appId}:${name}:${crypto.randomUUID()}`,
          { function: { appId, name, args, ...(embedBlockId ? { embedBlockId } : {}) } },
          { onResult, onFailed },
        );

      const describeApp = (appId: string, embedBlockId?: string) =>
        realtime.request("app:describe", { appId, ...(embedBlockId ? { embedBlockId } : {}) }, AppDescription);
      const listApps = () => realtime.request("app:list", {}, AppList).pipe(Effect.map((list) => list.apps));
      const appDashboard = (appId: string) =>
        api.json("GET", `/api/apps/${encodeURIComponent(appId)}`, Schema.Unknown, { failure: "Failed to load app dashboard" }).pipe(Effect.map((v) => v as AppDashboard));
      const appUpdateSettings = (appId: string, body: Partial<AppSettings>) =>
        api
          .json("PATCH", `/api/apps/${encodeURIComponent(appId)}/settings`, Schema.Unknown, { body, failure: "Failed to update app settings" })
          .pipe(Effect.map((v) => (v as { settings: AppSettings }).settings));
      const appShareableTables = (appId: string) =>
        api
          .json("GET", `/api/apps/${encodeURIComponent(appId)}/bindable-tables`, Schema.Unknown, { failure: "Failed to load tables" })
          .pipe(Effect.map((v) => (v as { tables: AppShareableTable[] }).tables));
      const appGrantTableAccess = (appId: string, tableId: string, access: "read" | "write" = "write") =>
        api
          .json("POST", `/api/apps/${encodeURIComponent(appId)}/tables/${encodeURIComponent(tableId)}/grant`, Schema.Unknown, {
            body: { access },
            failure: "Failed to grant app access",
          })
          .pipe(Effect.map((v) => (v as { schema: AppSchema }).schema));
      const appRunFunction = (appId: string, body: { name: string; kind: "query" | "mutation" | "action"; args: unknown }) =>
        api
          .json("POST", `/api/apps/${encodeURIComponent(appId)}/run`, Schema.Unknown, { body, failure: "Failed to run function" })
          .pipe(Effect.map((v) => v as AppRunResult));
      const appCreateKey = (appId: string, body: { name: string; kind: "deploy" | "server" }) =>
        api
          .json("POST", `/api/apps/${encodeURIComponent(appId)}/keys`, Schema.Unknown, { body, failure: "Failed to create key" })
          .pipe(Effect.map((v) => v as { key: AppKey; token: string }));
      const appRevokeKey = (appId: string, keyId: string) =>
        api.send("DELETE", `/api/apps/${encodeURIComponent(appId)}/keys/${encodeURIComponent(keyId)}`, { failure: "Failed to revoke key" }).pipe(Effect.asVoid);
      const appCreateOAuthClient = (appId: string, body: { name: string; redirectUris: string[] }) =>
        api
          .json("POST", `/api/apps/${encodeURIComponent(appId)}/oauth-clients`, Schema.Unknown, { body, failure: "Failed to create OAuth client" })
          .pipe(Effect.map((v) => (v as { client: AppOAuthClient }).client));
      const appUpdateOAuthClient = (appId: string, clientId: string, body: { name?: string; redirectUris?: string[] }) =>
        api
          .json("PATCH", `/api/apps/${encodeURIComponent(appId)}/oauth-clients/${encodeURIComponent(clientId)}`, Schema.Unknown, { body, failure: "Failed to update OAuth client" })
          .pipe(Effect.map((v) => (v as { client: AppOAuthClient }).client));
      const appDeleteOAuthClient = (appId: string, clientId: string) =>
        api.send("DELETE", `/api/apps/${encodeURIComponent(appId)}/oauth-clients/${encodeURIComponent(clientId)}`, { failure: "Failed to delete OAuth client" }).pipe(Effect.asVoid);
      const appRevokeOAuthGrant = (appId: string, grantId: string) =>
        api.send("DELETE", `/api/apps/${encodeURIComponent(appId)}/oauth-grants/${encodeURIComponent(grantId)}`, { failure: "Failed to revoke grant" }).pipe(Effect.asVoid);
      const appOAuthClient = (clientId: string, redirectUri: string) =>
        api
          .json("GET", `/api/app/oauth/clients/${encodeURIComponent(clientId)}`, Schema.Unknown, {
            query: { redirect_uri: redirectUri },
            failure: "Failed to load OAuth client",
          })
          .pipe(Effect.map((v) => (v as { client: AppOAuthConsentClient }).client));
      const appOAuthAuthorize = (body: {
        client_id: string;
        redirect_uri: string;
        code_challenge: string;
        code_challenge_method: string;
        state?: string;
      }) =>
        api
          .json("POST", "/api/app/oauth/authorize", Schema.Struct({ redirectTo: Schema.String }), {
            body,
            failure: "Failed to authorize external app",
          })
          .pipe(Effect.map((v) => v.redirectTo));
      const appRollback = (appId: string, deploymentId: string) =>
        api
          .json("POST", `/api/apps/${encodeURIComponent(appId)}/deployments/${encodeURIComponent(deploymentId)}/rollback`, Schema.Unknown, { failure: "Failed to roll back deployment" })
          .pipe(Effect.map((v) => (v as { schema: AppSchema }).schema));
      const appDeleteDeployment = (appId: string, deploymentId: string) =>
        api
          .send("DELETE", `/api/apps/${encodeURIComponent(appId)}/deployments/${encodeURIComponent(deploymentId)}`, { failure: "Failed to delete deployment" })
          .pipe(Effect.asVoid);
      const cliDeviceCode = (userCode: string) =>
        api
          .json("GET", `/api/cli/device-code/${encodeURIComponent(userCode)}`, Schema.Unknown, { failure: "Failed to load CLI login code" })
          .pipe(Effect.map((v) => v as CliDeviceCodeInfo));
      const cliApproveDeviceCode = (userCode: string) =>
        api
          .send("POST", `/api/cli/device-code/${encodeURIComponent(userCode)}/approve`, { failure: "Failed to approve CLI login" })
          .pipe(Effect.asVoid);
      const cliDenyDeviceCode = (userCode: string) =>
        api
          .send("POST", `/api/cli/device-code/${encodeURIComponent(userCode)}/deny`, { failure: "Failed to deny CLI login" })
          .pipe(Effect.asVoid);
      const cliListTokens = () =>
        api
          .json("GET", "/api/cli/tokens", Schema.Unknown, { failure: "Failed to load CLI logins" })
          .pipe(Effect.map((v) => (v as { tokens: readonly CliToken[] }).tokens));
      const cliRevokeToken = (tokenId: string) =>
        api
          .send("DELETE", `/api/cli/tokens/${encodeURIComponent(tokenId)}`, { failure: "Failed to revoke CLI login" })
          .pipe(Effect.asVoid);

      const liveQuery = (query: LiveTableQuery, onRows: (rows: TableRowsResponse) => void, onFailed: (reason: string) => void) => {
        const decode = Schema.decodeUnknownOption(TableRowsResponse);
        return realtime.liveQuery(`${query.tableId}:${query.viewId ?? ""}:${crypto.randomUUID()}`, query, {
          onResult: (result) => {
            const decoded = decode(result);
            if (decoded._tag !== "Some") return onFailed("Unexpected query result");
            const rows = decoded.value as TableRowsResponse;
            const state = app.getState();
            const { actorId, workspaceId } = state.auth;
            if (actorId && workspaceId) Effect.runFork(access.applyResponse(rows, workspaceId, actorId, state.authorization.generation));
            onRows(rows);
          },
          onFailed,
        });
      };

      const liveGroups = (
        tableId: string,
        request: TableGroupsRequest,
        onGroups: (groups: TableGroupsResponse) => void,
        onFailed: (reason: string) => void,
      ) => {
        const decode = Schema.decodeUnknownOption(TableGroupsResponse);
        return realtime.liveQuery(
          `${tableId}:groups:${request.viewId ?? ""}:${crypto.randomUUID()}`,
          { tableId, ...request },
          {
            onResult: (result) => {
              const decoded = decode(result);
              if (decoded._tag !== "Some") return onFailed("Unexpected grouped query result");
              const groups = decoded.value as TableGroupsResponse;
              const state = app.getState();
              const { actorId, workspaceId } = state.auth;
              if (actorId && workspaceId) Effect.runFork(access.applyResponse(groups, workspaceId, actorId, state.authorization.generation));
              onGroups(groups);
            },
            onFailed,
          },
        );
      };

      const localTableWindow = (
        tableId: string,
        viewId: string | null,
        viewQuery: TableMetadataResponse["viewQuery"],
        actorId: string,
        offset: number,
        limit: number,
      ) =>
        Effect.gen(function* () {
          const filter = viewQuery.filter && Object.keys(viewQuery.filter).length > 0 ? (viewQuery.filter as TableFilter) : null;
          const secured = securedFilter(filter, viewQuery.securityFilter, actorId);
          const window = yield* localDb.queryTableView(tableId, { filter: secured, orderBy: viewQuery.orderBy, viewId }, offset, limit);
          if (!window) return null;
          return {
            tableId,
            viewId,
            syncedAt: new Date().toISOString(),
            actors: window.people,
            people: window.people.map((person) => ({ ...person, active: true })),
            rows: window.rows as unknown as TableRow[],
            values: window.values as unknown as TableCellValue[],
            page: { limit, hasMore: false, nextCursor: null },
            query: { filter, orderBy: viewQuery.orderBy },
            local: { total: window.total, offset },
          };
        });

      const submit = (data: LocalSnapshot, operations: Operation[], required?: AccessRequirement[]) =>
        sync.submitLocalTransaction(data.workspace.id, data.actor.id, data.root.id, operations, { flush: false, ...(required ? { required } : {}) }).pipe(
          Effect.andThen(sync.flushOutbox(data.workspace.id, data.actor.id)),
        );

      const cellOperation = (data: LocalSnapshot, tableId: string, { rowId, fieldId, value, base, conflictId }: CellEdit): Operation => {
        const expected = ownEdits.next(rowId, fieldId, base, value, app.getState().sync.pendingOutboxCount > 0);
        return {
          command: "setTableCell",
          pointer: fieldPointer(data, "table_cell", `${rowId}:${fieldId}`),
          path: [],
          args: {
            tableId,
            rowId,
            fieldId,
            value,
            ...(expected === undefined ? {} : { base: expected as CellInput }),
            ...(conflictId ? { conflictId } : {}),
          },
        };
      };

      /** The names of the fields and rows the operations are about, as the table shows them. */
      const labelsFor = (tableId: string, operations: Operation[]): ChangeLabels => {
        const table = tables.getState().tables[tableId];
        const name = table?.availableTables.find((item) => item.id === tableId)?.name;
        const ids = operations.map((operation) => (operation.args ?? {}) as { rowId?: string; fieldId?: string });
        const fieldIds = new Set(ids.flatMap(({ fieldId }) => fieldId ?? []));
        const rowIds = new Set(ids.flatMap(({ rowId }) => rowId ?? []).slice(0, 50));
        return {
          ...(name ? { table: name } : {}),
          fields: Object.fromEntries(
            (table?.fields ?? [])
              .filter((field) => fieldIds.has(field.id))
              .map((field) => [
                field.id,
                { name: field.name, type: field.type, options: Object.fromEntries(field.options.map((option) => [option.id, option.name])) },
              ]),
          ),
          rows: Object.fromEntries(
            (table?.values ?? []).flatMap((value) =>
              value.type === "title" && rowIds.has(value.rowId) && typeof value.value === "string" ? [[value.rowId, value.value]] : [],
            ),
          ),
        };
      };

      /**
       * Done once the change is stored on this device: it's sent from there, now or when the server
       * is reachable again, so failing to send it isn't failing to save it.
       */
      const submitStored = (data: LocalSnapshot, operations: Operation[]) =>
        sync
          .submitLocalTransaction(data.workspace.id, data.actor.id, data.root.id, operations, { flush: false })
          .pipe(Effect.andThen(sync.flushOutbox(data.workspace.id, data.actor.id).pipe(Effect.ignore)));

      const submitCell = (data: LocalSnapshot, tableId: string, operations: Operation[], local = false, required?: AccessRequirement[]) => {
        let stored = false;
        return Effect.gen(function* () {
          const labels = labelsFor(tableId, operations);
          const kept = local && (yield* localDb.tableSyncState(tableId))?.complete;
          yield* sync.submitLocalTransaction(data.workspace.id, data.actor.id, data.root.id, operations, { flush: false, labels, required });
          stored = true;
          if (kept) {
            yield* sync.flushOutbox(data.workspace.id, data.actor.id).pipe(
              Effect.andThen(tableSync.sync(data.workspace.id, tableId)),
              Effect.ignore,
              Effect.forkDetach,
            );
            return;
          }
          yield* sync.flushOutbox(data.workspace.id, data.actor.id).pipe(Effect.ignore);
        }).pipe(Effect.tapError(() => Effect.sync(() => (stored ? undefined : ownEdits.cancel(operations)))));
      };

      const submitKeptRowOp = (data: LocalSnapshot, tableIds: string[], operations: Operation[]) =>
        Effect.gen(function* () {
          const states = yield* Effect.forEach(tableIds, (tableId) => localDb.tableSyncState(tableId));
          const keptIds = tableIds.filter((_id, index) => states[index]?.complete);
          if (keptIds.length > 0 || app.getState().sync.connection === "offline") {
            yield* sync.submitLocalTransaction(data.workspace.id, data.actor.id, data.root.id, operations, { flush: false });
            for (const tableId of keptIds) {
              if (typeof window !== "undefined") {
                window.dispatchEvent(new CustomEvent("local_table_changed", { detail: { tableId } }));
              }
            }
            yield* sync.flushOutbox(data.workspace.id, data.actor.id).pipe(
              Effect.andThen(
                Effect.forEach(keptIds, (tableId) => tableSync.sync(data.workspace.id, tableId), { discard: true }),
              ),
              Effect.ignore,
              Effect.forkDetach,
            );
            return;
          }
          yield* submitStored(data, operations);
        });

      const submitTableMeta = (data: LocalSnapshot, tableIds: string[], operations: Operation[]) =>
        submit(data, operations).pipe(
          Effect.andThen(
            Effect.forEach(
              tableIds,
              (tableId) =>
                Effect.gen(function* () {
                  if ((yield* localDb.tableSyncState(tableId))?.complete) {
                    yield* tableSync.sync(data.workspace.id, tableId);
                  }
                }),
              { discard: true },
            ),
          ),
        );

      const submitSynced = (data: LocalSnapshot, operations: Operation[], required?: AccessRequirement[]) =>
        Effect.gen(function* () {
          const { clientTransactionId } = yield* sync.submitLocalTransaction(data.workspace.id, data.actor.id, data.root.id, operations, {
            flush: false,
            ...(required ? { required } : {}),
          });
          yield* sync.flushOutbox(data.workspace.id, data.actor.id);
          // Rejected: the write fails. Still waiting to be sent (offline): it's saved here and
          // done for now. Accepted: done once the live queries show it.
          const queued = (yield* localDb.pendingOutbox()).find((transaction) => transaction.clientTransactionId === clientTransactionId);
          if (queued?.status === "failed") return yield* Effect.fail(new ServerError({ status: 422, message: queued.lastError ?? "The change was rejected", body: null }));
          if (!queued) yield* realtime.syncLiveQueries;
        });

      const fieldPointer = (data: LocalSnapshot, table: Operation["pointer"]["table"], id: string) => ({ table, id, workspaceId: data.workspace.id });

      return Tables.of({
        syncRowProperties: (pageId, parentId) =>
          Effect.gen(function* () {
            // Only table rows have properties; the parent's type is known here for all but rows of
            // tables not kept on this device.
            const parentType = parentId ? yield* localDb.blockType(parentId) : null;
            if (!parentId || (parentType !== null && parentType !== "table")) return null;
            const state = app.getState();
            const { actorId, workspaceId } = state.auth;
            const generation = state.authorization.generation;
            const [body, availableTables] = yield* Effect.all(
              [realtime.request("page:table_properties", { pageId }, RowPropertiesResponse), catalogOf(workspaceId)],
              { concurrency: "unbounded" },
            );
            if (actorId && workspaceId) yield* access.applyResponse(body, workspaceId, actorId, generation);
            return body.rowProperties ? ({ ...body.rowProperties, availableTables } as TableSyncResponse) : null;
          }),
        syncTable: (tableId, viewId, windowSize = 100, offset = 0, query) =>
          Effect.gen(function* () {
            const state = app.getState();
            const { actorId, workspaceId } = state.auth;
            const generation = state.authorization.generation;

            // The copy has all a view needs: no request, online or not.
            const kept = yield* localDb.keptViewMetadata(tableId, viewId ?? null);
            if (kept) {
              const { access: keptAccess, ...rest } = kept;
              const keptMetadata = { ...rest, syncedAt: new Date().toISOString() } as unknown as TableMetadataResponse;
              const metadata = query ? { ...keptMetadata, viewQuery: withQuery(keptMetadata.viewQuery, query) } : keptMetadata;
              // Only names related tables: without it they show unnamed.
              const availableTables = yield* catalogOf(workspaceId).pipe(Effect.orElseSucceed(() => []));
              if (keptAccess && actorId && workspaceId) yield* access.applyStructure(workspaceId, actorId, { [tableId]: keptAccess }, generation);
              const window = actorId
                ? yield* localTableWindow(tableId, viewId ?? null, metadata.viewQuery, actorId, offset, windowSize).pipe(
                    Effect.catch((err) =>
                      Effect.gen(function* () {
                        yield* Effect.logWarning("The table's copy couldn't be queried", err);
                        // No room for what views need (an index): the copy goes, as when it didn't fit.
                        if (/SQLITE_(FULL|IOERR)/.test(errorMessage(err))) yield* tableSync.notKept(tableId).pipe(Effect.ignore);
                        return null;
                      }),
                    ),
                  )
                : null;
              if (window) {
                const table: TableSyncResponse = { ...metadata, ...window, availableTables };
                tables.getState().putTable(table);
                return table;
              }
            }

            const [metadata, rows, availableTables] = yield* Effect.all(
              [
                api.json("GET", `/api/tables/${tableId}`, TableMetadataResponse, { query: { viewId }, failure: "Failed to load table metadata" }),
                api.json("POST", `/api/tables/${tableId}/query`, TableRowsResponse, {
                  body: { viewId, limit: 100, ...(query ? { filter: query.filter, orderBy: query.orderBy } : {}) },
                  failure: "Failed to load table rows",
                }),
                catalogOf(workspaceId),
              ],
              { concurrency: "unbounded" },
            );
            if (actorId && workspaceId) {
              yield* access.applyResponse(metadata, workspaceId, actorId, generation);
              yield* access.applyResponse(rows, workspaceId, actorId, generation);
            }
            const viewQuery = query ? withQuery(metadata.viewQuery as TableMetadataResponse["viewQuery"], query) : metadata.viewQuery;
            const table = { ...metadata, viewQuery, ...rows, availableTables, access: metadata.access } as TableSyncResponse;
            tables.getState().putTable(table);
            return table;
          }),
        localTableWindow,
        rowTitles: (tableId, rowIds, known) =>
          localDb.tableRowTitles(tableId, rowIds).pipe(
            Effect.map((titles) => {
              for (const value of known?.values ?? []) {
                if (value.type === "title" && !(value.rowId in titles)) titles[value.rowId] = typeof value.value === "string" ? value.value : "";
              }
              return titles;
            }),
          ),
        searchRows: (tableId, text, fields, limit = 20) =>
          Effect.gen(function* () {
            if ((yield* localDb.tableSyncState(tableId))?.complete) return yield* localDb.searchTableRows(tableId, text, limit);
            const title = fields.find((field) => field.type === "title");
            const rows = yield* queryRows(tableId, {
              limit,
              ...(title && text ? { filter: { fieldId: title.id, operator: "contains", value: text } } : {}),
            });
            const titles = new Map(rows.values.filter((value) => value.type === "title").map((value) => [value.rowId, String(value.value ?? "")]));
            return rows.rows.map((row) => ({ id: row.id, title: titles.get(row.id) ?? "" }));
          }),
        queryRows,
        queryGroups,
        loadMore: (table) =>
          Effect.gen(function* () {
            if (!table.page.hasMore || !table.page.nextCursor) return table;
            const next = yield* queryRows(table.tableId, {
              viewId: table.viewId ?? undefined,
              limit: table.page.limit,
              cursor: table.page.nextCursor,
              filter: table.query.filter,
              orderBy: table.query.orderBy,
            });
            const merged = mergeTablePage(table, next);
            tables.getState().putTable(merged);
            return merged;
          }),
        liveRows: (table, onRows, onFailed) =>
          liveQuery(
            {
              tableId: table.tableId,
              viewId: table.viewId ?? undefined,
              filter: table.query.filter,
              orderBy: table.query.orderBy,
              // The rows loaded, up to what one query returns.
              limit: Math.min(Math.max(table.rows.length, table.page.limit), 200),
            },
            onRows,
            onFailed,
          ),
        liveQuery,
        liveGroups,
        liveFunction,
        describeApp,
        appDashboard,
        appUpdateSettings,
        appShareableTables,
        appGrantTableAccess,
        appRunFunction,
        appCreateKey,
        appRevokeKey,
        appCreateOAuthClient,
        appUpdateOAuthClient,
        appDeleteOAuthClient,
        appRevokeOAuthGrant,
        appOAuthClient,
        appOAuthAuthorize,
        appRollback,
        appDeleteDeployment,
        cliDeviceCode,
        cliApproveDeviceCode,
        cliDenyDeviceCode,
        cliListTokens,
        cliRevokeToken,
        listApps,
        viewFields: (tableId, viewId) =>
          Effect.gen(function* () {
            const state = app.getState();
            const { actorId, workspaceId } = state.auth;
            const generation = state.authorization.generation;
            const metadata = yield* api.json("GET", `/api/tables/${tableId}`, TableMetadataResponse, { query: { viewId }, failure: "Failed to load the view's fields" });
            if (actorId && workspaceId) yield* access.applyResponse(metadata, workspaceId, actorId, generation);
            return metadata.fields as readonly TableField[];
          }),
        refreshRows: (table, rowIds) =>
          Effect.gen(function* () {
            const visibleIds = rowIds.filter((id) => table.rows.some((row) => row.id === id));
            if (visibleIds.length === 0) return table;
            const refreshed = yield* queryRows(table.tableId, {
              viewId: table.viewId ?? undefined,
              limit: Math.min(visibleIds.length, 200),
              rowIds: visibleIds,
              filter: table.query.filter,
              orderBy: table.query.orderBy,
            });
            const returnedIds = new Set(refreshed.rows.map((row) => row.id));
            const changedIds = new Set(visibleIds);
            const rowsById = new Map(refreshed.rows.map((row) => [row.id, row]));
            const merged: TableSyncResponse = {
              ...table,
              syncedAt: refreshed.syncedAt,
              rows: table.rows.filter((row) => !changedIds.has(row.id) || returnedIds.has(row.id)).map((row) => rowsById.get(row.id) ?? row),
              values: [...table.values.filter((value) => !changedIds.has(value.rowId)), ...refreshed.values],
              actors: mergeById(table.actors, refreshed.actors),
              people: mergeById(table.people, refreshed.people),
            };
            tables.getState().putTable(merged);
            return merged;
          }),
        createRow: (data, tableId) => {
          const rowId = crypto.randomUUID();
          return submitKeptRowOp(data, [tableId], [{ command: "createTableRow", pointer: fieldPointer(data, "block", rowId), path: [], args: { tableId } }]).pipe(Effect.as(rowId));
        },
        duplicateRow: (data, tableId, sourceRowId, beforeRowId) =>
          submitKeptRowOp(data, [tableId], [{ command: "duplicateTableRow", pointer: fieldPointer(data, "block", crypto.randomUUID()), path: [], args: { tableId, sourceRowId, beforeRowId } }]),
        duplicateRows: (data, tableId, sourceRowIds) =>
          sourceRowIds.length === 0
            ? Effect.void
            : submitKeptRowOp(
                data,
                [tableId],
                sourceRowIds.map((sourceRowId) => ({
                  command: "duplicateTableRow",
                  pointer: fieldPointer(data, "block", crypto.randomUUID()),
                  path: [],
                  args: { tableId, sourceRowId },
                })),
              ),
        deleteRow: (data, tableId, rowId) =>
          submitKeptRowOp(data, [tableId], [{ command: "deleteTableRow", pointer: fieldPointer(data, "block", rowId), path: [], args: { tableId } }]),
        deleteRows: (data, tableId, rowIds) =>
          rowIds.length === 0
            ? Effect.void
            : submitKeptRowOp(
                data,
                [tableId],
                rowIds.map((rowId) => ({
                  command: "deleteTableRow",
                  pointer: fieldPointer(data, "block", rowId),
                  path: [],
                  args: { tableId },
                })),
              ),
        restoreRow: (data, tableId, rowId, beforeRowId) =>
          submitKeptRowOp(data, [tableId], [{ command: "restoreTableRow", pointer: fieldPointer(data, "block", rowId), path: [], args: { tableId, beforeRowId } }]),
        reorderRow: (data, tableId, viewId, rowId, beforeRowId) =>
          submitKeptRowOp(data, [tableId], [{ command: "reorderTableRow", pointer: fieldPointer(data, "block", rowId), path: [], args: { tableId, viewId, beforeRowId } }]),
        moveRow: (data, sourceTableId, targetTableId, rowId, beforeRowId) =>
          submitKeptRowOp(data, [sourceTableId, targetTableId], [{ command: "moveTableRow", pointer: fieldPointer(data, "block", rowId), path: [], args: { sourceTableId, targetTableId, beforeRowId } }]),
        createField: (data, tableId, type, name, config) =>
          submitTableMeta(data, [tableId], [{
            command: "createTableField",
            pointer: fieldPointer(data, "table_field", crypto.randomUUID()),
            path: [],
            args: { tableId, name, type, rank: `a${Date.now()}`, config },
          }]),
        updateField: (data, tableId, fieldId, args) =>
          submitTableMeta(data, [tableId], [{ command: "updateTableField", pointer: fieldPointer(data, "table_field", fieldId), path: [], args: { tableId, ...args } }]),
        createInverseRelation: (data, sourceTableId, sourceFieldId, sourceConfig, targetTableId, inverseName) => {
          const inverseFieldId = crypto.randomUUID();
          const operations = buildCreateInverseRelationOperations({
            workspaceId: data.workspace.id,
            sourceTableId,
            sourceFieldId,
            sourceConfig,
            targetTableId,
            inverseFieldId,
            inverseName,
            inverseRank: `a${Date.now()}`,
          });
          return submitTableMeta(data, [...new Set([sourceTableId, targetTableId])], operations).pipe(Effect.as(inverseFieldId));
        },
        deleteField: (data, tableId, fieldId) =>
          submitTableMeta(data, [tableId], [{ command: "deleteTableField", pointer: fieldPointer(data, "table_field", fieldId), path: [], args: { tableId } }]),
        reorderField: (data, tableId, fieldId, beforeFieldId) =>
          submitTableMeta(data, [tableId], [{ command: "reorderTableField", pointer: fieldPointer(data, "table_field", fieldId), path: [], args: { tableId, beforeFieldId } }]),
        convertField: (data, tableId, fieldId, type, config = {}) =>
          submitTableMeta(data, [tableId], [{ command: "convertTableField", pointer: fieldPointer(data, "table_field", fieldId), path: [], args: { tableId, type, config } }]),
        createFieldOption: (data, tableId, fieldId, name, color = "gray", group) =>
          submitTableMeta(data, [tableId], [{
            command: "createTableFieldOption",
            pointer: fieldPointer(data, "table_field_option", crypto.randomUUID()),
            path: [],
            args: { tableId, fieldId, name, color, group, rank: `a${Date.now()}` },
          }]),
        updateFieldOption: (data, tableId, fieldId, optionId, args) =>
          submitTableMeta(data, [tableId], [{ command: "updateTableFieldOption", pointer: fieldPointer(data, "table_field_option", optionId), path: [], args: { tableId, fieldId, ...args } }]),
        deleteFieldOption: (data, tableId, fieldId, optionId) =>
          submitTableMeta(data, [tableId], [{ command: "deleteTableFieldOption", pointer: fieldPointer(data, "table_field_option", optionId), path: [], args: { tableId, fieldId } }]),
        reorderFieldOption: (data, tableId, fieldId, optionId, beforeOptionId) =>
          submitTableMeta(data, [tableId], [{ command: "reorderTableFieldOption", pointer: fieldPointer(data, "table_field_option", optionId), path: [], args: { tableId, fieldId, beforeOptionId } }]),
        setCell: (data, tableId, rowId, fieldId, value, options) =>
          submitCell(data, tableId, [cellOperation(data, tableId, { rowId, fieldId, value, base: options?.base, conflictId: options?.conflictId })], options?.local, options?.required),
        setCells: (data, tableId, edits, options) =>
          edits.length === 0
            ? Effect.void
            : submitCell(
                data,
                tableId,
                edits.map((edit) => cellOperation(data, tableId, edit)),
                options?.local,
              ),
        setRelation: (data, tableId, rowId, fieldId, previousTargetIds, nextTargetIds, options) => {
          const previous = new Set(previousTargetIds);
          const next = new Set(nextTargetIds);
          const pointer = fieldPointer(data, "table_cell", `${rowId}:${fieldId}`);
          const operations: Operation[] = [
            ...previousTargetIds.filter((id) => !next.has(id)).map((targetRowId) => ({
              command: "removeTableRelation" as const,
              pointer,
              path: [] as [],
              args: { tableId, rowId, fieldId, targetRowId },
            })),
            ...nextTargetIds.filter((id) => !previous.has(id)).map((targetRowId) => ({
              command: "addTableRelation" as const,
              pointer,
              path: [] as [],
              args: { tableId, rowId, fieldId, targetRowId },
            })),
          ];
          return operations.length > 0 ? submitCell(data, tableId, operations, options?.local) : Effect.void;
        },
        usableViews: (workspaceId) =>
          api
            .json("GET", `/api/workspaces/${workspaceId}/views`, UsableViews, { failure: "Failed to load views" })
            .pipe(Effect.map((body) => body.views)),
        tableCatalog: loadTableCatalog,
        tableStructure: (workspaceId, tableId) =>
          api.json("GET", `/api/workspaces/${workspaceId}/tables/${tableId}/structure`, TableStructure, { failure: "Failed to load the table" }),
        setPagesEnabled: (workspaceId, tableId, pagesEnabled) =>
          api
            .json(
              "PATCH",
              `/api/workspaces/${workspaceId}/tables/${tableId}/settings`,
              Schema.Struct({ table: TableStructure.fields.table }),
              { body: { pagesEnabled }, failure: "Failed to update table page settings" },
            )
            .pipe(Effect.map((body) => body.table)),
        createIndex: (workspaceId, tableId, index) =>
          api
            .json("POST", `/api/workspaces/${workspaceId}/tables/${tableId}/indexes`, Schema.Unknown, { body: { index }, failure: "Failed to add the index" })
            .pipe(Effect.asVoid),
        deleteIndex: (workspaceId, tableId, indexId) =>
          api
            .send("DELETE", `/api/workspaces/${workspaceId}/tables/${tableId}/indexes/${indexId}`, { failure: "Failed to delete the index" })
            .pipe(Effect.asVoid),
        indexCheck: (workspaceId, tableId, viewId, query) =>
          api.json("POST", `/api/workspaces/${workspaceId}/tables/${tableId}/views/${viewId}/index-check`, ViewIndexStatus, {
            body: query ?? {},
            failure: "Failed to check the indexes",
          }),
        viewState: (workspaceId, viewId) =>
          api
            .json("GET", `/api/workspaces/${workspaceId}/views/${viewId}/state`, ViewState, { failure: "Failed to load the view" })
            .pipe(Effect.map((body) => body.state)),
        setViewQuery: (data, viewId, properties) =>
          submit(data, [{ command: "update", pointer: fieldPointer(data, "block", viewId), path: [], args: { properties } }]),
        setFieldVisibility: (data, viewId, tableId, fieldId, visible) =>
          submit(data, [{ command: "setTableViewFieldVisibility", pointer: fieldPointer(data, "block", viewId), path: [], args: { tableId, fieldId, visible } }]),
        reorderViewField: (data, viewId, tableId, fieldId, beforeFieldId) =>
          submit(data, [{ command: "reorderTableViewField", pointer: fieldPointer(data, "block", viewId), path: [], args: { tableId, fieldId, beforeFieldId } }]),
        submit,
        submitSynced,
        viewTables: (workspaceId, viewIds) =>
          Effect.gen(function* () {
            const tables = yield* localDb.viewTables(workspaceId, viewIds);
            yield* access.load(workspaceId, [...viewIds, ...Object.values(tables)]);
            return tables;
          }),
      });
    }),
  );
}

function mergeById<T extends { id: string }>(current: T[], incoming: T[]): T[] {
  return Array.from(new Map([...current, ...incoming].map((item) => [item.id, item])).values());
}

function mergeTablePage(table: TableSyncResponse, page: TableRowsResponse): TableSyncResponse {
  return {
    ...table,
    syncedAt: page.syncedAt,
    rows: mergeById(table.rows, page.rows),
    values: Array.from(new Map([...table.values, ...page.values].map((value) => [`${value.rowId}:${value.fieldId}`, value])).values()),
    actors: mergeById(table.actors, page.actors),
    people: mergeById(table.people, page.people),
    page: page.page,
    query: page.query,
  };
}

/** What a reader sets on a view: its filter, the view's locked one included, and its order. */
export type ViewQuery = { filter: TableFilter | null; orderBy: TableOrder[] };

function withQuery(viewQuery: TableMetadataResponse["viewQuery"], query: ViewQuery): TableMetadataResponse["viewQuery"] {
  return { ...viewQuery, filter: query.filter ?? {}, orderBy: query.orderBy };
}
