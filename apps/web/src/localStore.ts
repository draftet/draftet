import type {
  CellDraft,
  ChangeLabels,
  ClientInfo,
  LocalPageRecord,
  LocalPageStore,
  LocalSnapshot,
  OutboxTransaction,
  PageSyncResponse,
  SidebarLayout,
  SidebarResponse,
  SidebarSection,
  StoredBlock,
  StoredWorkspace,
  StoredWorkspaceUser,
  UnsentCall,
} from "db-js";
import {
  applyOperationsToBlocks,
  blockContent,
  changedBlockIds,
  parseJson,
  rebasePendingTransactions,
  serializeJson,
  splitPageOperations,
  sqliteAddedColumns,
  sqliteDurableTables,
  sqliteSchema,
  sqliteSchemaVersion,
  writesContent,
  type BlockContent,
} from "db-js";
import type { Operation } from "protocol-js";
import { computedRollupValues, orderedRowIds, queryTableGroups as queryLocalTableGroups, readRows, rowsInQueryShape, viewMetadata, type KeptField, type TableQuery } from "./tableQuery.mjs";

type ViewMetadata = ReturnType<typeof viewMetadata<KeptField>>;
import type { TextResult } from "./blockText";
import type { PageChanges, PageLoadResponse } from "./client/schema";

export type { PageChanges, PageLoadResponse };

export type SqlValue = string | number | bigint | Uint8Array | null;

/** The SQLite database the store runs on (`localDb.worker.ts`). */
export type SqlDatabase = {
  /** Runs statements; with `params`, a single one. */
  run(sql: string, params?: SqlValue[]): void;
  /** The result of a single statement: its columns and rows, none if it returns nothing. */
  exec(sql: string, params?: SqlValue[]): Array<{ columns: string[]; values: SqlValue[][] }>;
};

/**
 * The database as one account on the device uses it: every row read or written is the
 * `user`'s (`user_id`), so accounts signed in on one device never see each other's data.
 */
export type UserDb = SqlDatabase & { readonly user: string };

/** The local store, for each account signed in on the device (`client/LocalDb.ts` names it). */
export type LocalStore = { forUser(user: string): BrowserSqlitePageStore };

export type KeptMerge = {
  clientMergeId: string;
  workspaceId: string;
  pageId: string;
  name: string;
  base: Record<string, BlockContent>;
  result: Record<string, BlockContent>;
  lastError: string | null;
};

export type BrowserSqlitePageStore = LocalPageStore & {
  saveClientInfo(info: ClientInfo, token: string): Promise<void>;
  loadClientInfo(): Promise<ClientInfo | null>;
  /** The accounts signed in on this device, the active one first. */
  loadAccounts(): Promise<Array<StoredWorkspaceUser & { token: string; workspace: StoredWorkspace; active: boolean }>>;
  setActiveAccount(userId: string): Promise<void>;
  /**
   * Takes the account's data off the device. With `keepUnsent`, what the server doesn't have yet
   * stays, and is sent once the same user signs in here again.
   */
  removeAccount(userId: string, options?: { keepUnsent?: boolean }): Promise<void>;
  /** Whether what's stored outlasts the tab. */
  isPersistent(): Promise<boolean>;
  /** How many changes of the user only this device has. */
  unsentCount(): Promise<number>;
  /** What the server refused or never got, for the person to decide on, oldest first. */
  unsentChanges(workspaceId: string): Promise<UnsentChanges>;
  /** Sends the refused transaction again with the next flush. */
  retryTransaction(clientTransactionId: string): Promise<void>;
  /** Drops a transaction for good; the kept tables that showed it. */
  discardTransaction(clientTransactionId: string): Promise<string[]>;
  /**
   * Puts a transaction of its own for each operation in the transaction's place, so one the
   * server refuses doesn't take the others with it; `false` when there's only one.
   */
  splitTransaction(clientTransactionId: string): Promise<boolean>;
  /** Whether the operations need a row whose creation waits here (`kept`). */
  needKeptRow(operations: Operation[]): Promise<boolean>;
  saveCall(call: UnsentCall): Promise<void>;
  updateCall(requestId: string, status: UnsentCall["status"], lastError: string | null): Promise<void>;
  dropCall(requestId: string): Promise<void>;
  queuedCalls(workspaceId: string): Promise<UnsentCall[]>;
  saveDraft(draft: CellDraft): Promise<void>;
  dropDraft(rowId: string, fieldId: string, tabId: string): Promise<void>;
  saveSidebar(response: SidebarResponse): Promise<void>;
  loadSidebar(workspaceId: string, userId: string): Promise<SidebarResponse>;
  /**
   * The sidebar's tree: the workspace's live structure pages, without table rows; with `ids`,
   * those of them.
   */
  structure(workspaceId: string, ids?: string[]): Promise<StructureBlocks>;
  /** The tables of the views `viewIds` this device keeps (the page sync keeps every view the user can see). */
  viewTables(workspaceId: string, viewIds: string[]): Promise<Record<string, string>>;
  /** The user's capabilities on each structure page (views too), as the structure sent them; with `ids`, on those. */
  structureAccess(workspaceId: string, ids?: string[]): Promise<Record<string, string>>;
  markPageOpened(pageBlockId: string, workspaceId: string, openedAt: string): Promise<void>;
  setPageOffline(pageBlockId: string, workspaceId: string, offlineEnabled: boolean): Promise<void>;
  pageRecord(pageBlockId: string): Promise<LocalPageRecord | null>;
  recentPages(limit?: number): Promise<StoredBlock[]>;
  savePageSync(response: PageSyncResponse | PageLoadResponse): Promise<void>;
  loadPage(pageBlockId: string): Promise<LocalSnapshot | null>;
  /** What of the blocks `ids` is in the page now, for patching a loaded snapshot of it. */
  pageChanges(pageBlockId: string, ids: string[]): Promise<PageBlockChanges>;
  textState(blockId: string): Promise<Uint8Array | null>;
  /** The stored block's type; `null` if it isn't stored. */
  blockType(blockId: string): Promise<string | null>;
  saveText(results: TextResult[]): Promise<void>;
  applyLocalTransaction(transaction: {
    id: string;
    workspaceId: string;
    actorId: string;
    deviceId: string;
    clientTransactionId: string;
    clientCreatedAt: string;
    operations: Operation[];
    labels?: ChangeLabels | null;
  }, textResults?: TextResult[], offline?: boolean): Promise<string[]>;
  enqueueOutbox(transaction: Omit<OutboxTransaction, "status" | "attemptCount" | "lastError">): Promise<void>;
  /** Transactions to send, in order. Held ones aren't sent: they go into offline merges. */
  pendingOutbox(): Promise<OutboxTransaction[]>;
  /** One of `pendingOutbox`, or `null` when it's no longer among them. */
  pendingTransaction(clientTransactionId: string): Promise<OutboxTransaction | null>;
  /** How many `unsentOutbox` has. */
  unsentOutboxCount(): Promise<number>;
  /** Transactions the server hasn't accepted yet, held ones included. */
  unsentOutbox(): Promise<OutboxTransaction[]>;
  /** Holds the page edits of the transactions not sent yet, as when they're made offline. */
  holdUnsent(workspaceId: string): Promise<void>;
  heldTransactions(workspaceId: string): Promise<OutboxTransaction[]>;
  /** Each block changed since the server last confirmed it, as it was then; `null` if created here. */
  offlineBases(workspaceId: string): Promise<Map<string, BlockContent | null>>;
  /** The blocks `ids` and the blocks above them, deleted ones included. */
  blocksWithAncestors(workspaceId: string, ids: string[]): Promise<StoredBlock[]>;
  /** The held transactions went into offline merges: they're done, and so are their blocks' bases. */
  finishOfflineMerges(workspaceId: string, clientTransactionIds: string[]): Promise<void>;
  markOutboxAccepted(clientTransactionId: string): Promise<void>;
  /**
   * The server refused the transaction: `rejected` drops it, `kept` keeps it here until the
   * device reconnects (`releaseKept`). Either way it's no longer sent, and its blocks' bases go.
   */
  markOutboxRefused(clientTransactionId: string, status: "rejected" | "kept", error: string): Promise<void>;
  /** The kept transactions are sent again. */
  releaseKept(workspaceId: string): Promise<void>;
  /** An offline merge the server refused, kept to be sent again when the device reconnects. */
  keepMerge(merge: KeptMerge): Promise<void>;
  keptMerges(workspaceId: string): Promise<KeptMerge[]>;
  dropKeptMerge(clientMergeId: string): Promise<void>;
  /** Where the workspace's last catch-up (`pageSync.ts`) ended; `null` before the first. */
  pageCursor(workspaceId: string): Promise<string | null>;
  /**
   * Stores changed pages' rows and versions (`Backend.PageSync`) and drops removed pages with
   * their content. With `keepOnly` (a catch-up that started over, done), the workspace's pages
   * not in it go too. Pages with changes not sent yet keep their local row.
   */
  applyPageChanges(
    workspaceId: string,
    changes: PageChanges,
    options?: { cursor?: string; keepOnly?: Set<string> },
  ): Promise<void>;
  /** Pages kept on this device besides the structure: kept offline, or opened recently. */
  keptPageIds(workspaceId: string): Promise<string[]>;
  /** Pages kept offline whose content is older than their version. */
  outdatedOfflinePages(workspaceId: string): Promise<string[]>;
  /**
   * One step of keeping the table's copy (`Backend.TableSync`): loads the next part, or once the
   * copy is complete the changes since its cursor, from the server at `tableUrl` with `token`, and
   * stores it. `again`: there's more to load. Other calls go first between the writes.
   */
  syncTableStep(workspaceId: string, tableId: string, tableUrl: string, token: string | null): Promise<TableSyncStep>;
  /** How far the table's copy on this device is; `null` if there's none. */
  tableSyncState(tableId: string): Promise<TableSyncState | null>;
  /** Drops the table's copy. */
  forgetTable(tableId: string): Promise<void>;
  /**
   * A window of a view on the table's copy (`tableQuery.mjs`), in the shape of the server's row
   * queries; `null` until the copy is complete.
   */
  queryTableView(tableId: string, query: TableQuery, offset: number, limit: number): Promise<TableViewWindow | null>;
  /**
   * Grouped rows of a view on the table's copy (`tableQuery.mjs`), in the shape of
   * `POST /api/tables/:table_id/groups`; `null` until the copy is complete or if not groupable.
   */
  queryTableGroups(
    tableId: string,
    request: {
      viewId?: string | null;
      groupByFieldId: string;
      filter?: TableQuery["filter"] | Record<string, never> | null;
      orderBy?: TableQuery["orderBy"];
      groupOrder?: string[];
      hideEmptyGroups?: boolean;
      perGroupLimit?: number;
      limit?: number;
    },
  ): Promise<ReturnType<typeof queryLocalTableGroups>>;
  /**
   * What a view of the table's copy shows besides rows (`viewMetadata`), with the user's
   * capabilities on the table (`access`: those on the page it's in, `null` when not known);
   * `null` until the copy is complete, or without the view's block.
   */
  keptViewMetadata(tableId: string, viewId: string | null): Promise<(ViewMetadata & { access: string | null }) | null>;
  /** The workspace's tables the user can relate to, as last saved (`null`: none). */
  tableCatalog(workspaceId: string): Promise<unknown[] | null>;
  saveTableCatalog(workspaceId: string, tables: unknown[]): Promise<void>;
  /** The titles of rows of a kept table, by id. */
  tableRowTitles(tableId: string, rowIds: string[]): Promise<Record<string, string>>;
  /** Rows of a kept table whose title contains `text`, by title. */
  searchTableRows(tableId: string, text: string, limit: number): Promise<Array<{ id: string; title: string }>>;
  /** The tables on pages this device keeps (`keptPageIds`). */
  keptTableIds(workspaceId: string): Promise<string[]>;
  /** The tables with a copy on this device. */
  syncedTableIds(workspaceId: string): Promise<string[]>;
  /** The page's known version and the version of its stored content (`null`: none stored). */
  pageVersion(pageId: string): Promise<{ version: number; contentVersion: number | null }>;
};

/**
 * Blocks of a page as stored (`pageChanges`): `root` if it was among them, `blocks` those of
 * them in its content (child pages as links), `removed` the others.
 */
export type PageBlockChanges = { root: StoredBlock | null; blocks: StoredBlock[]; removed: string[] };

export type UnsentChanges = {
  /** Sent as soon as possible, nothing to decide. */
  waiting: number;
  transactions: OutboxTransaction[];
  /** Offline edits of pages, with the text they hold. */
  merges: Array<Pick<KeptMerge, "clientMergeId" | "pageId" | "lastError"> & { title: string; text: string }>;
  calls: UnsentCall[];
  drafts: CellDraft[];
};

export type TableSyncState = { cursor: string | null; loadAfter: string | null; complete: boolean };

/** A window of a view on a kept table (`queryTableView`). */
export type TableViewWindow = {
  total: number;
  offset: number;
  rows: Array<Record<string, unknown> & { id: string }>;
  values: Array<{ tableId: string; rowId: string; fieldId: string; type: string; value: unknown; updatedAt: string | null; updatedBy: string | null }>;
  people: Array<{ id: string; name: string; avatar?: string | null }>;
};

/**
 * A step of `syncTableStep`: the response's `status` (0: the server wasn't reached; 507: the
 * copy couldn't be stored and was dropped), whether to
 * go on (`again`), and whether the copy changed.
 */
export type TableSyncStep = {
  status: number;
  again: boolean;
  changed: boolean;
  /** Field numbers whose cells changed, unless rows came, went or moved (`null`). */
  cellsOnly?: number[] | null;
};

/**
 * A row of a kept table (`Backend.TableSync.load/4`): `[id, rank, title, createdAt, createdBy,
 * updatedAt, updatedBy, uniqueNumber, cells]`, `cells` its other values keyed by field number.
 */
export type TableRow = [
  string,
  number | null,
  string | null,
  string | null,
  string | null,
  string | null,
  string | null,
  number | null,
  Record<string, unknown>,
];

type TableRows = {
  rows: TableRow[];
  /** Places of rows in views ordered by hand: `[view id, row id, rank]` in parts. */
  positions: unknown[];
  /** The people the rows name. */
  people: Array<{ id: string }>;
};

/** What views of a kept table need besides its fields and rows (`kept_table_view_settings`). */
type TableSettings = {
  viewFilters?: Record<string, unknown>;
  taskSource?: unknown;
};

/**
 * A part of a table's load (`Backend.TableSync.load/4`); the first has the schema, settings and
 * cursor.
 */
export type TableLoadPart = TableRows & TableSettings & {
  positions: Array<[string, string, number]>;
  tableId: string;
  cursor?: string;
  fields: unknown[] | null;
  hasMore: boolean;
  after: string | null;
};

/**
 * A table's changes (`Backend.TableSync.changes/3`): `rows` whole; `cells` one field's changed
 * values, `[row id, value]` with `null` for emptied ones.
 */
export type TableChanges = TableRows & TableSettings & {
  /** Rows whose place in a view changed; `null`: they follow the table's order there again. */
  positions: Array<{ view: string; rows: Array<[string, number | null]> }>;
  tableId: string;
  cursor: string;
  fields: unknown[] | null;
  cells: Array<{ n: number; rows: Array<[string, unknown]> }>;
  removed: string[];
};

/** Structure pages as stored, with the user's capabilities on each (`structure`). */
export type StructureBlocks = { blocks: StoredBlock[]; access: Record<string, string> };

/**
 * The local store's queries, run in the worker that owns the database (`client/LocalDb.ts`).
 * In a database of another schema, what the server can send again is dropped and created again;
 * what only this device has stays (`sqliteDurableTables`).
 */
export function createLocalStore(raw: SqlDatabase, { persistent = true } = {}): LocalStore {
  const version = Number(raw.exec("PRAGMA user_version")[0]?.values[0]?.[0] ?? 0);
  if (version === sqliteSchemaVersion) raw.run(sqliteSchema);
  else {
    // All or nothing: a tab closed halfway leaves the database as it was.
    inTransaction(raw, () => {
      const tables = rows(raw, "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'").map((row) => String(row.name));
      for (const table of tables) if (!sqliteDurableTables.includes(table)) raw.run(`DROP TABLE "${table}"`);
      for (const [table, column, definition] of sqliteAddedColumns) {
        if (!tables.includes(table)) continue;
        const columns = rows(raw, `SELECT name FROM pragma_table_info('${table}')`).map((row) => String(row.name));
        if (!columns.includes(column)) raw.run(`ALTER TABLE ${table} ADD COLUMN ${column} ${definition}`);
      }
      raw.run(sqliteSchema);
      for (const row of rows(raw, "SELECT DISTINCT user_id FROM blocks")) dropSentBlocks(raw, String(row.user_id));
      raw.run(`PRAGMA user_version = ${sqliteSchemaVersion}`);
    });
  }
  // Accepted transactions were kept before.
  raw.run("DELETE FROM outbox_transactions WHERE status = 'accepted'");

  // Shared by the accounts' stores, keyed by user and table.
  const tableSteps = new Map<string, Promise<void>>();
  // Tables whose step runs, by user and table: changes made meanwhile go on their rows once it's done.
  const tablesSyncing = new Set<string>();
  // The rows of views in order (`queryTableView`), until rows of their table come, go or move,
  // or cells of the fields they filter or sort by change.
  const viewOrders = new Map<string, { version: string; rowIds: Int32Array }>();
  const tableVersions = new Map<string, { rows: number; fields: Map<number, number> }>();
  const stores = new Map<string, BrowserSqlitePageStore>();

  return {
    forUser(user) {
      let store = stores.get(user);
      if (!store) {
        store = userStore({ run: (sql, params) => raw.run(sql, params), exec: (sql, params) => raw.exec(sql, params), user });
        stores.set(user, store);
      }
      return store;
    },
  };

  function userStore(db: UserDb): BrowserSqlitePageStore {
  const versionOf = (tableId: string) => {
    const key = `${db.user}:${tableId}`;
    const version = tableVersions.get(key) ?? { rows: 0, fields: new Map<number, number>() };
    tableVersions.set(key, version);
    return version;
  };
  const tableChanged = (tableId: string, cellsOnly: number[] | null = null) => {
    const version = versionOf(tableId);
    if (cellsOnly === null) version.rows += 1;
    else for (const n of cellsOnly) version.fields.set(n, (version.fields.get(n) ?? 0) + 1);
  };

  return {
    async saveClientInfo(info, token) {
      saveClientInfo(db, info, token);
    },

    async loadClientInfo() {
      return loadClientInfo(db);
    },

    async loadAccounts() {
      return loadAccounts(db);
    },

    async setActiveAccount(userId) {
      db.run("UPDATE account_sessions SET active = CASE WHEN workspace_user_id = ? THEN 1 ELSE 0 END", [userId]);
    },

    // Signed out: the account's data leaves the device with it, but for what would be lost.
    async removeAccount(userId, { keepUnsent = false } = {}) {
      inTransaction(db, () => {
        const keep = keepUnsent && unsentCount(db, userId) > 0;
        db.run("DELETE FROM account_sessions WHERE workspace_user_id = ?", [userId]);
        if (!keep) db.run("DELETE FROM outbox_transactions WHERE actor_id = ?", [userId]);
        else db.run("DELETE FROM outbox_transactions WHERE actor_id = ? AND status = 'accepted'", [userId]);
        for (const table of userTables) {
          if (!keep || !unsentTables.includes(table)) db.run(`DELETE FROM ${table} WHERE user_id = ?`, [userId]);
        }
        if (keep) dropSentBlocks(db, userId);
      });
      for (const key of [...tableVersions.keys(), ...viewOrders.keys(), ...tableSteps.keys()]) {
        if (key.startsWith(`${userId}:`)) {
          tableVersions.delete(key);
          viewOrders.delete(key);
          tableSteps.delete(key);
        }
      }
      stores.delete(userId);
    },

    async isPersistent() {
      return persistent;
    },

    async unsentCount() {
      return unsentCount(db, db.user);
    },

    async unsentChanges(workspaceId) {
      const transactions = rows(
        db,
        "SELECT * FROM outbox_transactions WHERE actor_id = ? AND workspace_id = ? AND status NOT IN ('accepted', 'pushing') ORDER BY rowid",
        [db.user, workspaceId],
      )
        .map(deserializeOutbox)
        .filter((transaction) => writesContent(transaction.operations as Operation[]));
      const undecided = transactions.filter((transaction) => transaction.status === "rejected" || transaction.status === "kept");
      const calls = rows(db, "SELECT * FROM unsent_calls WHERE user_id = ? AND workspace_id = ? ORDER BY rowid", [db.user, workspaceId]).map(deserializeCall);
      // A call still waiting for its answer isn't lost; one this old has none coming (its tab is gone).
      const unanswered = new Date(Date.now() - 5 * 60_000).toISOString();
      const lost = calls.filter((call) => call.status === "failed" || (call.status === "sending" && call.createdAt < unanswered));
      return {
        waiting: transactions.length - undecided.length + calls.filter((call) => call.status === "queued").length,
        transactions: undecided,
        merges: rows(db, "SELECT * FROM kept_merges WHERE user_id = ? AND workspace_id = ? ORDER BY created_at", [db.user, workspaceId]).map((row) => {
          const pageId = String(row.page_id);
          const result = parseJson<Record<string, BlockContent>>(String(row.result_json));
          const textOf = (content: BlockContent) => content.textSpans.map((span) => span.insert).join("");
          const page = firstRow(db, "SELECT text FROM blocks WHERE user_id = ? AND id = ?", [db.user, pageId]);
          return {
            clientMergeId: String(row.client_merge_id),
            pageId,
            title: result[pageId] ? textOf(result[pageId]) : String(page?.text ?? ""),
            text: Object.entries(result)
              .filter(([id, content]) => id !== pageId && content.alive)
              .map(([, content]) => textOf(content))
              .filter(Boolean)
              .join("\n"),
            lastError: row.last_error === null ? null : String(row.last_error),
          };
        }),
        calls: lost,
        drafts: rows(db, "SELECT * FROM cell_drafts WHERE user_id = ? AND workspace_id = ? ORDER BY updated_at", [db.user, workspaceId]).map((row) => ({
          workspaceId: String(row.workspace_id),
          tableId: String(row.table_id),
          rowId: String(row.row_id),
          fieldId: String(row.field_id),
          value: String(row.value),
          base: parseJson<string | null>(String(row.base_json)),
          labels: row.labels_json === null ? null : parseJson<ChangeLabels>(String(row.labels_json)),
          tabId: String(row.tab_id),
          updatedAt: String(row.updated_at),
        })),
      };
    },

    async retryTransaction(clientTransactionId) {
      db.run(
        "UPDATE outbox_transactions SET status = 'pending', updated_at = ? WHERE actor_id = ? AND client_transaction_id = ? AND status IN ('rejected', 'kept')",
        [new Date().toISOString(), db.user, clientTransactionId],
      );
    },

    async discardTransaction(clientTransactionId) {
      const row = firstRow(db, "SELECT * FROM outbox_transactions WHERE actor_id = ? AND client_transaction_id = ? AND status IN ('rejected', 'kept')", [
        db.user,
        clientTransactionId,
      ]);
      if (!row) return [];
      const transaction = deserializeOutbox(row);
      // One put off showed in its tables: the server's values do again, with the other changes.
      const tableIds = transaction.status === "kept" ? keptTableIdsOf(transaction.operations as Operation[]) : [];
      inTransaction(db, () => {
        db.run("DELETE FROM outbox_transactions WHERE actor_id = ? AND id = ?", [db.user, transaction.id]);
        for (const tableId of tableIds) {
          restoreKeptTableBases(db, tableId);
          reapplyUnsentTableOperations(db, tableId);
        }
      });
      for (const tableId of tableIds) tableChanged(tableId);
      return tableIds;
    },

    async splitTransaction(clientTransactionId) {
      const row = firstRow(db, "SELECT rowid AS position, * FROM outbox_transactions WHERE actor_id = ? AND client_transaction_id = ? AND status IN ('pending', 'failed')", [
        db.user,
        clientTransactionId,
      ]);
      const refused = row && deserializeOutbox(row);
      if (!refused || refused.operations.length < 2) return false;

      const position = Number(row.position);
      const parts = refused.operations.length;
      inTransaction(db, () => {
        db.run("DELETE FROM outbox_transactions WHERE id = ?", [refused.id]);
        // Those after it make room, so the order stays. Over negative numbers: each must be free
        // at every moment.
        db.run("UPDATE outbox_transactions SET rowid = -(rowid + ?) WHERE rowid > ?", [parts, position]);
        db.run("UPDATE outbox_transactions SET rowid = -rowid WHERE rowid < 0");
        refused.operations.forEach((operation, index) => {
          const id = crypto.randomUUID();
          enqueueOutboxRow(db, { ...refused, id, clientTransactionId: crypto.randomUUID(), operations: [operation] });
          db.run("UPDATE outbox_transactions SET rowid = ? WHERE id = ?", [position + index, id]);
        });
      });
      return true;
    },

    async needKeptRow(operations) {
      const rowIds = new Set(operations.map((operation) => (operation.args as { rowId?: unknown } | undefined)?.rowId ?? operation.pointer.id));
      return rows(db, "SELECT operations_json FROM outbox_transactions WHERE actor_id = ? AND status = 'kept'", [db.user]).some((row) =>
        parseJson<Operation[]>(String(row.operations_json)).some(
          (operation) => ["createTableRow", "duplicateTableRow", "restoreTableRow"].includes(operation.command) && rowIds.has(operation.pointer.id),
        ),
      );
    },

    async saveCall(call) {
      db.run(
        `INSERT OR REPLACE INTO unsent_calls (user_id, request_id, workspace_id, app_id, embed_block_id, kind, name, args_json, status, last_error, created_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        [db.user, call.requestId, call.workspaceId, call.appId, call.embedBlockId, call.kind, call.name, serializeJson(call.args ?? {}), call.status, call.lastError, call.createdAt],
      );
    },

    async updateCall(requestId, status, lastError) {
      db.run("UPDATE unsent_calls SET status = ?, last_error = ? WHERE user_id = ? AND request_id = ?", [status, lastError, db.user, requestId]);
    },

    async dropCall(requestId) {
      db.run("DELETE FROM unsent_calls WHERE user_id = ? AND request_id = ?", [db.user, requestId]);
    },

    async queuedCalls(workspaceId) {
      return rows(db, "SELECT * FROM unsent_calls WHERE user_id = ? AND workspace_id = ? AND status = 'queued' ORDER BY rowid", [db.user, workspaceId]).map(
        deserializeCall,
      );
    },

    async saveDraft(draft) {
      db.run(
        `INSERT OR REPLACE INTO cell_drafts (user_id, row_id, field_id, tab_id, workspace_id, table_id, value, base_json, labels_json, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        [
          db.user,
          draft.rowId,
          draft.fieldId,
          draft.tabId,
          draft.workspaceId,
          draft.tableId,
          draft.value,
          serializeJson(draft.base),
          serializeJson(withLocalLabels(db, draft.tableId, [draft.rowId], draft.labels)),
          draft.updatedAt,
        ],
      );
    },

    async dropDraft(rowId, fieldId, tabId) {
      db.run("DELETE FROM cell_drafts WHERE user_id = ? AND row_id = ? AND field_id = ? AND tab_id = ?", [db.user, rowId, fieldId, tabId]);
    },

    async saveSidebar(response) {
      saveSidebar(db, response);
    },

    async loadSidebar(workspaceId, userId) {
      return loadSidebar(db, workspaceId, userId);
    },

    syncTableStep(workspaceId, tableId, tableUrl, token) {
      // Steps of one table follow each other, also when several tabs keep it.
      const stepKey = `${db.user}:${tableId}`;
      const previous = tableSteps.get(stepKey) ?? Promise.resolve();
      const step = previous.then(async (): Promise<TableSyncStep> => {
        tablesSyncing.add(stepKey);
        try {
          const before = locallyChangedRows(db, tableId);
          const result = await syncTableStep(db, workspaceId, tableId, tableUrl, token);
          // The changes still in the outbox, also those made during the step, on top.
          tablesSyncing.delete(stepKey);
          let reapplied = false;
          let undone = false;
          inTransaction(db, () => {
            restoreKeptTableBases(db, tableId);
            reapplied = reapplyUnsentTableOperations(db, tableId);
            // A change the server didn't take (refused, or a conflict) is gone from the rows without
            // anything new from the server.
            const after = keptRowContents(db, tableId, [...before.keys()]);
            undone = [...before].some(([rowId, content]) => after.get(rowId) !== content);
          });
          if (undone) result.changed = true;
          if (reapplied || undone) tableChanged(tableId);
          else if (result.changed || result.again) tableChanged(tableId, result.again ? null : (result.cellsOnly ?? null));
          return result;
        } catch (err) {
          tablesSyncing.delete(stepKey);
          // The database can't hold the copy (its storage is full, say): it goes, views ask the
          // server.
          console.warn("Keeping the table on this device failed", err);
          tableChanged(tableId);
          try {
            await deleteTableRows(db, tableId);
            db.run("DELETE FROM kept_tables WHERE user_id = ? AND table_id = ?", [db.user, tableId]);
          } catch {
            // Freed or not, the copy isn't used.
          }
          return { status: 507, again: false, changed: true };
        }
      });
      tableSteps.set(
        stepKey,
        step.then(
          () => undefined,
          () => undefined,
        ),
      );
      return step;
    },

    async tableSyncState(tableId) {
      return tableSyncState(db, tableId);
    },

    async queryTableView(tableId, query, offset, limit) {
      const kept = firstRow(db, "SELECT complete, fields_json, people_json FROM kept_tables WHERE user_id = ? AND table_id = ?", [db.user, tableId]);
      if (!kept || Number(kept.complete) !== 1) return null;
      const fields = parseJson<KeptField[]>(String(kept.fields_json));
      const people = Object.values(parseJson<Record<string, TableViewWindow["people"][number]>>(String(kept.people_json)));
      // The table's fields and people only (a related table's).
      if (limit === 0) return { total: 0, offset, people, rows: [], values: [] };
      // Made when a view first needs it, so loading a copy doesn't keep it current row by row.
      db.run("CREATE INDEX IF NOT EXISTS kept_table_rows_rank_idx ON kept_table_rows (user_id, table_id, rank, row_id)");
      const tableVersion = versionOf(tableId);
      const fieldNumbers = new Map(fields.map((field) => [field.id, field.n]));
      const dependsOn = queryFieldIds(query).map((id) => fieldNumbers.get(id) ?? -1);
      const version = [tableVersion.rows, ...dependsOn.map((n) => tableVersion.fields.get(n) ?? 0)].join(".");
      const key = `${db.user}:${tableId}:${JSON.stringify(query)}`;
      let order = viewOrders.get(key);
      if (order?.version !== version) {
        order = { version, rowIds: orderedRowIds(db, tableId, query) };
        viewOrders.set(key, order);
      }
      const window = { total: order.rowIds.length, rows: readRows(db, order.rowIds.subarray(offset, offset + limit)) };
      const shaped = rowsInQueryShape(tableId, fields, window.rows);
      // Rollups the server doesn't store come from the related table's copy, when it's kept.
      const values = [...shaped.values, ...computedRollupValues(db, tableId, fields, window.rows)];
      return { total: window.total, offset, people, rows: shaped.rows, values };
    },

    async queryTableGroups(tableId, request) {
      const kept = firstRow(db, "SELECT complete, fields_json, people_json FROM kept_tables WHERE user_id = ? AND table_id = ?", [db.user, tableId]);
      if (!kept || Number(kept.complete) !== 1) return null;
      const fields = parseJson<KeptField[]>(String(kept.fields_json));
      const people = Object.values(parseJson<Record<string, TableViewWindow["people"][number]>>(String(kept.people_json)));
      db.run("CREATE INDEX IF NOT EXISTS kept_table_rows_rank_idx ON kept_table_rows (user_id, table_id, rank, row_id)");
      return queryLocalTableGroups(db, tableId, fields, people, request);
    },

    async keptViewMetadata(tableId, viewId) {
      const kept = firstRow(
        db,
        `SELECT t.complete, t.fields_json, s.view_filters_json, s.task_source_json FROM kept_tables t
         JOIN kept_table_view_settings s ON s.user_id = t.user_id AND s.table_id = t.table_id
         WHERE t.user_id = ? AND t.table_id = ?`,
        [db.user, tableId],
      );
      if (!kept || Number(kept.complete) !== 1) return null;
      const view = viewId ? firstRow(db, "SELECT properties_json FROM blocks WHERE user_id = ? AND id = ? AND alive = 1", [db.user, viewId]) : null;
      if (viewId && !view) return null;
      const properties = view ? parseJson<Record<string, unknown>>(String(view.properties_json)) : null;
      if (viewId && properties?.tableBlockId !== tableId) return null;
      const table = firstRow(db, "SELECT parent_id, access_mask, properties_json FROM blocks WHERE user_id = ? AND id = ?", [db.user, tableId]);
      const tableProperties = table?.properties_json ? parseJson<Record<string, unknown>>(String(table.properties_json)) : null;
      const pagesEnabled = tableProperties?.pagesEnabled !== false;
      const parent = table?.parent_id ? firstRow(db, "SELECT type FROM blocks WHERE user_id = ? AND id = ?", [db.user, String(table.parent_id)]) : null;
      const schemaOwnedByApp = parent?.type === "app";
      const page = table?.access_mask == null && table ? pageAbove(db, table.parent_id) : null;
      const mask = table?.access_mask ?? (page ? firstRow(db, "SELECT access_mask FROM blocks WHERE user_id = ? AND id = ?", [db.user, page])?.access_mask : null);
      return {
        ...viewMetadata({
          tableId,
          viewId,
          fields: parseJson<KeptField[]>(String(kept.fields_json)),
          properties,
          taskSource: parseJson<unknown>(String(kept.task_source_json)),
          schemaOwnedByApp,
          pagesEnabled,
        }),
        access: mask === null || mask === undefined ? null : String(mask),
      };
    },

    async tableCatalog(workspaceId) {
      const row = firstRow(db, "SELECT tables_json FROM table_catalogs WHERE user_id = ? AND workspace_id = ?", [db.user, workspaceId]);
      return row ? parseJson<unknown[]>(String(row.tables_json)) : null;
    },

    async saveTableCatalog(workspaceId, tables) {
      db.run("INSERT OR REPLACE INTO table_catalogs (user_id, workspace_id, tables_json) VALUES (?, ?, ?)", [db.user, workspaceId, serializeJson(tables)]);
    },

    async tableRowTitles(tableId, rowIds) {
      const titles: Record<string, string> = {};
      for (const chunk of chunks(rowIds)) {
        for (const row of rows(db, `SELECT row_id, title FROM kept_table_rows WHERE user_id = ? AND table_id = ? AND row_id IN (${chunk.map(() => "?").join(", ")})`, [db.user, tableId, ...chunk])) {
          titles[String(row.row_id)] = row.title === null ? "" : String(row.title);
        }
      }
      return titles;
    },

    async searchTableRows(tableId, text, limit) {
      const pattern = `%${text.toLowerCase().replaceAll("\\", "\\\\").replaceAll("%", "\\%").replaceAll("_", "\\_")}%`;
      return rows(
        db,
        `SELECT row_id, title FROM kept_table_rows
         WHERE user_id = ? AND table_id = ? AND n_lower(coalesce(title, '')) LIKE ? ESCAPE '\\'
         ORDER BY n_lower(coalesce(title, '')) COLLATE en, row_id LIMIT ?`,
        [db.user, tableId, pattern, limit],
      ).map((row) => ({ id: String(row.row_id), title: row.title === null ? "" : String(row.title) }));
    },

    async forgetTable(tableId) {
      tableChanged(tableId);
      await deleteTableRows(db, tableId);
      db.run("DELETE FROM kept_tables WHERE user_id = ? AND table_id = ?", [db.user, tableId]);
    },

    async syncedTableIds(workspaceId) {
      return rows(db, "SELECT table_id FROM kept_tables WHERE user_id = ? AND workspace_id = ?", [db.user, workspaceId]).map((row) => String(row.table_id));
    },

    async keptTableIds(workspaceId) {
      const kept = new Set(keptPageIds(db, workspaceId));
      // A table is a page of its own, or sits inside a kept page or app.
      const tables = rows(
        db,
        `SELECT id, parent_id FROM blocks
         WHERE user_id = ? AND workspace_id = ? AND type = 'table' AND alive = 1`,
        [db.user, workspaceId],
      )
        .filter((row) => kept.has(String(row.id)) || kept.has(pageAbove(db, row.parent_id) ?? ""))
        .map((row) => String(row.id));
      // And the tables of views kept: a view in a kept page, or one opened on its own (a view
      // shared with the user, whose table they may not see).
      const viewed = rows(
        db,
        `SELECT id, parent_id, json_extract(properties_json, '$.tableBlockId') AS table_id FROM blocks
         WHERE user_id = ? AND workspace_id = ? AND type = 'table_view' AND alive = 1`,
        [db.user, workspaceId],
      )
        .filter((row) => row.table_id && (kept.has(String(row.id)) || kept.has(pageAbove(db, row.parent_id) ?? "")))
        .map((row) => String(row.table_id));
      return [...new Set([...tables, ...viewed])];
    },

    async pageChanges(pageBlockId, ids) {
      const found = new Map(
        chunks(ids).flatMap((chunk) => rows(db, `SELECT * FROM blocks WHERE user_id = ? AND id IN (${chunk.map(() => "?").join(", ")})`, [db.user, ...chunk])).map(
          (row) => [String(row.id), deserializeBlock(row)],
        ),
      );
      const changes: PageBlockChanges = { root: null, blocks: [], removed: [] };
      for (const id of ids) {
        const block = found.get(id);
        if (id === pageBlockId && block) changes.root = block;
        else if (block?.alive && inPage(db, block, pageBlockId)) changes.blocks.push(block);
        else changes.removed.push(id);
      }
      return changes;
    },

    async viewTables(workspaceId, viewIds) {
      const found = chunks(viewIds).flatMap((chunk) =>
        rows(
          db,
          `SELECT id, json_extract(properties_json, '$.tableBlockId') AS table_id FROM blocks
           WHERE user_id = ? AND workspace_id = ? AND type = 'table_view' AND id IN (${chunk.map(() => "?").join(", ")})`,
          [db.user, workspaceId, ...chunk],
        ),
      );
      return Object.fromEntries(found.filter((row) => typeof row.table_id === "string").map((row) => [String(row.id), String(row.table_id)]));
    },

    async structureAccess(workspaceId, ids) {
      const query = "SELECT id, access_mask FROM blocks WHERE user_id = ? AND workspace_id = ? AND access_mask IS NOT NULL";
      const found = ids
        ? chunks(ids).flatMap((chunk) => rows(db, `${query} AND id IN (${chunk.map(() => "?").join(", ")})`, [db.user, workspaceId, ...chunk]))
        : rows(db, query, [db.user, workspaceId]);
      return Object.fromEntries(found.map((row) => [String(row.id), String(row.access_mask)]));
    },

    async structure(workspaceId, ids) {
      const found = ids
        ? chunks(ids).flatMap((chunk) => structureRows(db, workspaceId, `AND b.id IN (${chunk.map(() => "?").join(", ")})`, chunk))
        : structureRows(db, workspaceId, "", []);
      return {
        blocks: found.map(deserializeBlock),
        access: Object.fromEntries(found.filter((row) => row.access_mask).map((row) => [String(row.id), String(row.access_mask)])),
      };
    },

    async saveSnapshot(snapshot) {
      db.run("BEGIN");
      try {
        saveSnapshot(db, snapshot);
        db.run("COMMIT");
      } catch (error) {
        db.run("ROLLBACK");
        throw error;
      }
    },

    async loadSnapshot() {
      return loadSnapshot(db);
    },

    async markPageOpened(pageBlockId, workspaceId, openedAt) {
      db.run(
        `INSERT INTO local_pages (
          user_id,
          page_block_id,
          workspace_id,
          offline_enabled,
          last_opened_at
        ) VALUES (?, ?, ?, 0, ?)
        ON CONFLICT(user_id, page_block_id) DO UPDATE SET
          workspace_id = excluded.workspace_id,
          last_opened_at = excluded.last_opened_at`,
        [db.user, pageBlockId, workspaceId, openedAt],
      );
    },

    async setPageOffline(pageBlockId, workspaceId, offlineEnabled) {
      const now = new Date().toISOString();
      db.run(
        `INSERT INTO local_pages (
          user_id,
          page_block_id,
          workspace_id,
          offline_enabled,
          last_opened_at
        ) VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(user_id, page_block_id) DO UPDATE SET
          workspace_id = excluded.workspace_id,
          offline_enabled = excluded.offline_enabled`,
        [db.user, pageBlockId, workspaceId, offlineEnabled ? 1 : 0, now],
      );
    },

    async pageRecord(pageBlockId) {
      return loadPageRecord(db, pageBlockId);
    },

    async recentPages(limit = 20) {
      return rows(
        db,
        `SELECT b.*
         FROM local_pages lp
         JOIN blocks b ON b.user_id = lp.user_id AND b.id = lp.page_block_id
         WHERE lp.user_id = ? AND b.alive = 1
         ORDER BY lp.last_opened_at DESC
         LIMIT ?`,
        [db.user, limit],
      ).map(deserializeBlock);
    },

    async savePageSync(response) {
      savePageSync(db, response);
    },

    async loadPage(pageBlockId) {
      return loadPage(db, pageBlockId);
    },

    async blockType(blockId) {
      const row = firstRow(db, "SELECT type FROM blocks WHERE user_id = ? AND id = ?", [db.user, blockId]);
      return row ? String(row.type) : null;
    },

    async textState(blockId) {
      const [row] = rows(db, "SELECT text_state FROM blocks WHERE user_id = ? AND id = ?", [db.user, blockId]);
      return row?.text_state instanceof Uint8Array ? row.text_state : null;
    },

    async saveText(results) {
      for (const result of results) putText(db, result.blockId, result.state, result.text, result.spans);
    },

    async applyLocalTransaction(transaction, textResults = [], offline = false) {
      db.run("BEGIN");
      try {
        // Offline, and while earlier offline edits wait for their merge, page edits are held.
        const hold = offline || rows(db, "SELECT 1 FROM outbox_transactions WHERE actor_id = ? AND workspace_id = ? AND status = 'held' LIMIT 1", [
          db.user,
          transaction.workspaceId,
        ]).length > 0;
        enqueueSplit(db, { ...transaction, labels: labelsOf(db, transaction) }, hold);
        const existingBlocks = blocksForOperations(db, transaction.workspaceId, transaction.operations);
        const changedBlocks = applyOperationsToBlocks(
          existingBlocks,
          transaction.workspaceId,
          transaction.clientCreatedAt,
          transaction.operations,
          transaction.actorId,
        );

        const changed = new Set([
          ...changedBlockIds(existingBlocks, changedBlocks, transaction.operations),
          ...textResults.map((result) => result.blockId),
        ]);
        recordBases(db, transaction.workspaceId, transaction.clientTransactionId, existingBlocks, changed);

        for (const block of changedBlocks) {
          upsertBlock(db, block);
        }

        for (const result of textResults) {
          putText(db, result.blockId, result.state, result.text, result.spans);
        }

        for (const operation of transaction.operations) {
          if (operation.command === "setTableCell") dropSavedDraft(db, operation.args);
          applySidebarOperation(db, transaction.workspaceId, transaction.actorId, operation);
        }
        const tables = applyKeptTableOperations(
          db,
          transaction.operations,
          transaction.actorId,
          transaction.clientCreatedAt,
          new Set(keptTableIdsOf(transaction.operations).filter((id) => !tablesSyncing.has(`${db.user}:${id}`))),
        );
        db.run("COMMIT");
        for (const [tableId, fieldNumbers] of tables) tableChanged(tableId, fieldNumbers && [...fieldNumbers]);
        return [...changed, ...changedBlocks.map((block) => block.id)];
      } catch (error) {
        db.run("ROLLBACK");
        throw error;
      }
    },

    async enqueueOutbox(transaction) {
      enqueueOutboxRow(db, transaction);
    },

    async pendingOutbox() {
      return rows(
        db,
        `SELECT *
         FROM outbox_transactions
         WHERE actor_id = ? AND status IN ('pending', 'failed')
         ORDER BY rowid`,
        [db.user],
      ).map(deserializeOutbox);
    },

    async pendingTransaction(clientTransactionId) {
      const row = firstRow(db, "SELECT * FROM outbox_transactions WHERE actor_id = ? AND client_transaction_id = ? AND status IN ('pending', 'failed')", [
        db.user,
        clientTransactionId,
      ]);
      return row ? deserializeOutbox(row) : null;
    },

    async unsentOutboxCount() {
      const row = firstRow(db, "SELECT COUNT(*) AS count FROM outbox_transactions WHERE actor_id = ? AND status IN ('pending', 'failed', 'held')", [db.user]);
      return Number(row?.count ?? 0);
    },

    async unsentOutbox() {
      return rows(
        db,
        `SELECT *
         FROM outbox_transactions
         WHERE actor_id = ? AND status IN ('pending', 'failed', 'held')
         ORDER BY rowid`,
        [db.user],
      ).map(deserializeOutbox);
    },

    async holdUnsent(workspaceId) {
      db.run("BEGIN");
      try {
        const pending = rows(db, "SELECT * FROM outbox_transactions WHERE actor_id = ? AND workspace_id = ? AND status IN ('pending', 'failed') ORDER BY rowid", [db.user, workspaceId])
          .map(deserializeOutbox)
          .filter((transaction) => splitPageOperations(transaction.operations as Operation[]).page.length > 0);
        if (pending.length > 0) {
          const order = rows(db, "SELECT id FROM outbox_transactions ORDER BY rowid").map((row) => String(row.id));
          const parts = new Map<string, string[]>();
          for (const transaction of pending) {
            db.run("DELETE FROM outbox_transactions WHERE actor_id = ? AND id = ?", [db.user, transaction.id]);
            const last = Number(firstRow(db, "SELECT COALESCE(MAX(rowid), 0) AS last FROM outbox_transactions")?.last ?? 0);
            enqueueSplit(db, { ...transaction, operations: transaction.operations as Operation[] }, true);
            parts.set(transaction.id, rows(db, "SELECT id FROM outbox_transactions WHERE rowid > ? ORDER BY rowid", [last]).map((row) => String(row.id)));
          }
          // The parts go where the whole was: others, put off too, may build on them. Over negative
          // numbers: each must be free at every moment.
          order.flatMap((id) => parts.get(id) ?? [id]).forEach((id, index) => db.run("UPDATE outbox_transactions SET rowid = ? WHERE id = ?", [-(index + 1), id]));
          db.run("UPDATE outbox_transactions SET rowid = -rowid WHERE rowid < 0");
        }
        db.run("COMMIT");
      } catch (error) {
        db.run("ROLLBACK");
        throw error;
      }
    },

    async heldTransactions(workspaceId) {
      return rows(
        db,
        "SELECT * FROM outbox_transactions WHERE actor_id = ? AND workspace_id = ? AND status = 'held' ORDER BY rowid",
        [db.user, workspaceId],
      ).map(deserializeOutbox);
    },

    async offlineBases(workspaceId) {
      return new Map(
        rows(db, "SELECT block_id, content_json FROM local_bases WHERE user_id = ? AND workspace_id = ?", [db.user, workspaceId]).map((row) => [
          String(row.block_id),
          row.content_json === null ? null : parseJson<BlockContent>(String(row.content_json)),
        ]),
      );
    },

    async blocksWithAncestors(workspaceId, ids) {
      return chunks(ids).flatMap((chunk) =>
        rows(
          db,
          `WITH RECURSIVE up(id) AS (
             SELECT value FROM json_each(?)
             UNION
             SELECT b.parent_id FROM up JOIN blocks b ON b.user_id = ? AND b.id = up.id WHERE b.parent_id IS NOT NULL
           )
           SELECT b.* FROM up JOIN blocks b ON b.user_id = ? AND b.id = up.id WHERE b.workspace_id = ?`,
          [serializeJson(chunk), db.user, db.user, workspaceId],
        ).map(deserializeBlock),
      );
    },

    async finishOfflineMerges(workspaceId, clientTransactionIds) {
      db.run("BEGIN");
      try {
        for (const id of clientTransactionIds) {
          db.run("DELETE FROM outbox_transactions WHERE actor_id = ? AND workspace_id = ? AND client_transaction_id = ? AND status = 'held'", [
            db.user,
            workspaceId,
            id,
          ]);
          db.run("DELETE FROM local_bases WHERE user_id = ? AND workspace_id = ? AND last_transaction_id = ?", [db.user, workspaceId, id]);
        }
        db.run("COMMIT");
      } catch (error) {
        db.run("ROLLBACK");
        throw error;
      }
    },

    async markOutboxAccepted(clientTransactionId) {
      inTransaction(db, () => {
        // Nothing reads it anymore; kept, each would make finding the next ones slower.
        db.run("DELETE FROM outbox_transactions WHERE actor_id = ? AND client_transaction_id = ?", [db.user, clientTransactionId]);
        // Accepted in order, so a block whose last change this was is as the server has it.
        db.run("DELETE FROM local_bases WHERE user_id = ? AND last_transaction_id = ?", [db.user, clientTransactionId]);
      });
    },

    async pageCursor(workspaceId) {
      const row = firstRow(db, "SELECT value FROM meta WHERE user_id = ? AND key = ?", [db.user, pageCursorKey(workspaceId)]);
      return row ? String(row.value) : null;
    },

    async applyPageChanges(workspaceId, changes, { cursor, keepOnly } = {}) {
      db.run("BEGIN");
      try {
        const unsent = unsentBlockIds(db, workspaceId);
        for (const { version, access, ...page } of changes.pages) {
          if (!unsent.has(page.id)) upsertBlock(db, page);
          if (access) db.run("UPDATE blocks SET access_mask = ? WHERE user_id = ? AND id = ?", [access, db.user, page.id]);
          db.run(
            `INSERT INTO page_versions (user_id, page_id, workspace_id, version) VALUES (?, ?, ?, ?)
             ON CONFLICT(user_id, page_id) DO UPDATE SET version = MAX(page_versions.version, excluded.version)`,
            [db.user, page.id, workspaceId, version],
          );
        }
        for (const id of changes.removed) deletePage(db, workspaceId, id, unsent);
        if (keepOnly) {
          for (const id of structurePageIds(db, workspaceId)) {
            if (!keepOnly.has(id)) deletePage(db, workspaceId, id, unsent);
          }
        }
        reapplyPendingTransactions(db, workspaceId);
        if (cursor !== undefined) db.run("INSERT OR REPLACE INTO meta (user_id, key, value) VALUES (?, ?, ?)", [db.user, pageCursorKey(workspaceId), cursor]);
        db.run("COMMIT");
      } catch (error) {
        db.run("ROLLBACK");
        throw error;
      }
    },

    async keptPageIds(workspaceId) {
      return keptPageIds(db, workspaceId);
    },

    async outdatedOfflinePages(workspaceId) {
      return rows(
        db,
        `SELECT lp.page_block_id FROM local_pages lp
         LEFT JOIN page_versions v ON v.user_id = lp.user_id AND v.page_id = lp.page_block_id
         WHERE lp.user_id = ? AND lp.workspace_id = ? AND lp.offline_enabled = 1
           AND (v.content_version IS NULL OR v.content_version < v.version)`,
        [db.user, workspaceId],
      ).map((row) => String(row.page_block_id));
    },

    async pageVersion(pageId) {
      const row = firstRow(db, "SELECT version, content_version FROM page_versions WHERE user_id = ? AND page_id = ?", [db.user, pageId]);
      return {
        version: row ? Number(row.version) : 0,
        contentVersion: row?.content_version === null || row?.content_version === undefined ? null : Number(row.content_version),
      };
    },

    async markOutboxRefused(clientTransactionId, status, error) {
      db.run("BEGIN");
      try {
        db.run(
          `UPDATE outbox_transactions
           SET status = ?,
               attempt_count = attempt_count + 1,
               last_error = ?,
               updated_at = ?
           WHERE actor_id = ? AND client_transaction_id = ?`,
          [status, error, new Date().toISOString(), db.user, clientTransactionId],
        );
        db.run("DELETE FROM local_bases WHERE user_id = ? AND last_transaction_id = ?", [db.user, clientTransactionId]);
        db.run("COMMIT");
      } catch (error) {
        db.run("ROLLBACK");
        throw error;
      }
    },

    async releaseKept(workspaceId) {
      db.run("UPDATE outbox_transactions SET status = 'pending', updated_at = ? WHERE actor_id = ? AND workspace_id = ? AND status = 'kept'", [
        new Date().toISOString(),
        db.user,
        workspaceId,
      ]);
    },

    async keepMerge(merge) {
      db.run(
        `INSERT INTO kept_merges (user_id, client_merge_id, workspace_id, page_id, name, base_json, result_json, last_error, created_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
         ON CONFLICT(user_id, client_merge_id) DO UPDATE SET last_error = excluded.last_error`,
        [
          db.user,
          merge.clientMergeId,
          merge.workspaceId,
          merge.pageId,
          merge.name,
          serializeJson(merge.base),
          serializeJson(merge.result),
          merge.lastError,
          new Date().toISOString(),
        ],
      );
    },

    async keptMerges(workspaceId) {
      return rows(db, "SELECT * FROM kept_merges WHERE user_id = ? AND workspace_id = ? ORDER BY created_at", [db.user, workspaceId]).map((row) => ({
        clientMergeId: String(row.client_merge_id),
        workspaceId: String(row.workspace_id),
        pageId: String(row.page_id),
        name: String(row.name),
        base: parseJson<Record<string, BlockContent>>(String(row.base_json)),
        result: parseJson<Record<string, BlockContent>>(String(row.result_json)),
        lastError: row.last_error === null ? null : String(row.last_error),
      }));
    },

    async dropKeptMerge(clientMergeId) {
      db.run("DELETE FROM kept_merges WHERE user_id = ? AND client_merge_id = ?", [db.user, clientMergeId]);
    },
  };
  }
}

/**
 * Enqueues the transaction; with `hold`, its page edits are held for the offline merge and the rest
 * goes into a transaction of its own, sent as usual.
 */
function enqueueSplit(
  db: UserDb,
  transaction: Omit<OutboxTransaction, "status" | "attemptCount" | "lastError"> & { operations: Operation[] },
  hold: boolean,
): void {
  if (!hold) return enqueueOutboxRow(db, transaction);

  const { page, other } = splitPageOperations(transaction.operations);
  if (page.length > 0) enqueueOutboxRow(db, { ...transaction, operations: page }, "held");
  if (other.length > 0) {
    const split = page.length > 0 ? { id: crypto.randomUUID(), clientTransactionId: crypto.randomUUID() } : {};
    enqueueOutboxRow(db, { ...transaction, ...split, operations: other });
  }
}

/**
 * Keeps each changed block as it was before its first change the server hasn't confirmed: the base
 * of an offline merge. Remembers the last transaction to change it, so the base goes once that's
 * accepted.
 */
function recordBases(db: UserDb, workspaceId: string, clientTransactionId: string, before: StoredBlock[], changed: Set<string>): void {
  const byId = new Map(before.map((block) => [block.id, block]));
  for (const id of changed) {
    const block = byId.get(id);
    db.run(
      `INSERT INTO local_bases (user_id, block_id, workspace_id, content_json, last_transaction_id)
       VALUES (?, ?, ?, ?, ?)
       ON CONFLICT(user_id, block_id) DO UPDATE SET last_transaction_id = excluded.last_transaction_id`,
      [db.user, id, workspaceId, block ? serializeJson(blockContent(block)) : null, clientTransactionId],
    );
  }
}

/** What was typed and is now in the outbox isn't a draft any more, also if the tab closes right now. */
function dropSavedDraft(db: UserDb, { rowId, fieldId, value }: { rowId: string; fieldId: string; value: unknown }): void {
  if (value !== null && typeof value !== "string" && typeof value !== "number") return;
  db.run("DELETE FROM cell_drafts WHERE user_id = ? AND row_id = ? AND field_id = ? AND TRIM(value) = TRIM(?)", [db.user, rowId, fieldId, String(value ?? "")]);
}

function enqueueOutboxRow(
  db: UserDb,
  transaction: Omit<OutboxTransaction, "status" | "attemptCount" | "lastError">,
  status: "pending" | "held" = "pending",
): void {
  const now = new Date().toISOString();
  db.run(
    `INSERT INTO outbox_transactions (
      id,
      workspace_id,
      actor_id,
      device_id,
      client_transaction_id,
      client_created_at,
      operations_json,
      status,
      attempt_count,
      created_at,
      updated_at,
      labels_json
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?)
    ON CONFLICT(workspace_id, actor_id, device_id, client_transaction_id) DO NOTHING`,
    [
      transaction.id,
      transaction.workspaceId,
      transaction.actorId,
      transaction.deviceId,
      transaction.clientTransactionId,
      transaction.clientCreatedAt,
      serializeJson(transaction.operations),
      status,
      now,
      now,
      transaction.labels ? serializeJson(transaction.labels) : null,
    ],
  );
}

function savePageSync(db: UserDb, response: PageSyncResponse | PageLoadResponse): void {
  db.run("BEGIN");
  try {
    upsertWorkspace(db, response.workspace);
    upsertActor(db, response.workspace.id, response.actor);
    db.run(
      `INSERT INTO local_pages (
        user_id,
        page_block_id,
        workspace_id,
        offline_enabled,
        last_opened_at,
        last_synced_at,
        sync_cursor_time
      ) VALUES (?, ?, ?, 0, ?, ?, ?)
      ON CONFLICT(user_id, page_block_id) DO UPDATE SET
        workspace_id = excluded.workspace_id,
        last_synced_at = excluded.last_synced_at,
        sync_cursor_time = excluded.sync_cursor_time`,
      [db.user, response.pageId, response.workspace.id, new Date().toISOString(), response.syncedAt, response.syncedAt],
    );

    for (const { textState, ...block } of response.blocks) {
      upsertBlock(db, block, textState ? base64Bytes(textState) : null);
    }

    if ("version" in response) {
      const unsent = unsentBlockIds(db, response.workspace.id);
      for (const id of response.removed ?? []) {
        if (!unsent.has(id)) db.run("DELETE FROM blocks WHERE user_id = ? AND id = ? AND workspace_id = ?", [db.user, id, response.workspace.id]);
      }

      // Changes since a version complete only content at least that new: the content may have been
      // dropped (`deletePage`) while they loaded.
      const stored = firstRow(db, "SELECT content_version FROM page_versions WHERE user_id = ? AND page_id = ?", [db.user, response.pageId])?.content_version;
      const complete = response.since === undefined || (stored !== null && stored !== undefined && Number(stored) >= response.since);
      db.run(
        `INSERT INTO page_versions (user_id, page_id, workspace_id, version, content_version) VALUES (?, ?, ?, ?, ?)
         ON CONFLICT(user_id, page_id) DO UPDATE SET
           version = MAX(page_versions.version, excluded.version),
           content_version = excluded.content_version`,
        [db.user, response.pageId, response.workspace.id, response.version, complete ? response.version : (stored ?? null)],
      );
    }

    reapplyPendingTransactions(db, response.workspace.id);

    db.run("COMMIT");
  } catch (error) {
    db.run("ROLLBACK");
    throw error;
  }
}

/**
 * Server rows just written can predate the transactions still in the outbox; apply those again on
 * top so local changes the server hasn't accepted yet (a new block in its parent's children) stay.
 */
function reapplyPendingTransactions(db: UserDb, workspaceId: string): void {
  const pending = rows(db, "SELECT * FROM outbox_transactions WHERE actor_id = ? AND workspace_id = ? AND status IN ('pending', 'failed', 'held')", [
    db.user,
    workspaceId,
  ]).map(deserializeOutbox);
  if (pending.length === 0) return;

  const blocks = blocksForOperations(db, workspaceId, pending.flatMap((transaction) => transaction.operations as Operation[]));
  for (const block of rebasePendingTransactions(blocks, pending)) upsertBlock(db, block);
}

/**
 * The blocks operations work on: those they name and the parents those are in now (moving a block
 * takes it out of its parent).
 */
function blocksForOperations(db: UserDb, workspaceId: string, operations: Operation[]): StoredBlock[] {
  const ids = new Set<string>();
  const add = (value: unknown) => {
    if (typeof value === "string" && value) ids.add(value);
  };
  for (const operation of operations) {
    add(operation.pointer.id);
    const args = (operation.args ?? {}) as Record<string, unknown>;
    for (const key of ["id", "parentId", "parent_id", "afterId", "beforeId"]) add(args[key]);
    if (Array.isArray(args.ids)) args.ids.forEach(add);
  }
  if (ids.size === 0) return [];

  const named = blocksByIds(db, workspaceId, [...ids]);
  const parentIds = named.map((block) => block.parentId).filter((id): id is string => !!id && !ids.has(id));
  return [...named, ...blocksByIds(db, workspaceId, [...new Set(parentIds)])];
}

function blocksByIds(db: UserDb, workspaceId: string, ids: string[]): StoredBlock[] {
  return chunks(ids).flatMap((chunk) =>
    rows(db, `SELECT * FROM blocks WHERE user_id = ? AND workspace_id = ? AND id IN (${chunk.map(() => "?").join(", ")})`, [db.user, workspaceId, ...chunk]).map(
      deserializeBlock,
    ),
  );
}

function pageCursorKey(workspaceId: string): string {
  return `page_cursor:${workspaceId}`;
}

/** The tables whose rows belong to a user (`user_id`); the outbox and sessions name theirs otherwise. */
const userTables = [
  "meta",
  "workspaces",
  "workspace_users",
  "sidebar_sections",
  "sidebar_items",
  "actors",
  "blocks",
  "local_pages",
  "page_versions",
  "local_bases",
  "kept_tables",
  "kept_table_view_settings",
  "table_catalogs",
  "kept_table_rows",
  "kept_view_positions",
  "kept_table_bases",
  "kept_view_position_bases",
  "kept_merges",
  "unsent_calls",
  "cell_drafts",
];

/** Those of them that hold what the server doesn't have. */
const unsentTables = ["blocks", "local_bases", "kept_merges", "unsent_calls", "cell_drafts"];

/** How many changes of the user the server doesn't have, those it refused included. */
function unsentCount(db: SqlDatabase, userId: string): number {
  const transactions = rows(db, "SELECT operations_json FROM outbox_transactions WHERE actor_id = ? AND status NOT IN ('accepted', 'pushing')", [userId]).filter((row) =>
    writesContent(parseJson<Operation[]>(String(row.operations_json))),
  );
  const others = ["kept_merges", "unsent_calls", "cell_drafts"].map((table) =>
    Number(firstRow(db, `SELECT count(*) AS n FROM ${table} WHERE user_id = ?`, [userId])?.n ?? 0),
  );
  return transactions.length + others.reduce((sum, count) => sum + count, 0);
}

/** Drops the user's blocks but those changed here and not sent, with the blocks above them (`offlineMerges`). */
function dropSentBlocks(db: SqlDatabase, userId: string): void {
  db.run(
    `DELETE FROM blocks WHERE user_id = ? AND id NOT IN (
       WITH RECURSIVE up(id) AS (
         SELECT block_id FROM local_bases WHERE user_id = ?
         UNION
         SELECT b.parent_id FROM up JOIN blocks b ON b.user_id = ? AND b.id = up.id WHERE b.parent_id IS NOT NULL
       )
       SELECT id FROM up
     )`,
    [userId, userId, userId],
  );
}

/** At most this many rows of a change are named. */
const labelledRows = 50;

function labelsOf(db: UserDb, transaction: { operations: Operation[]; labels?: ChangeLabels | null }): ChangeLabels | null {
  const [tableId] = keptTableIdsOf(transaction.operations);
  if (!tableId) return transaction.labels ?? null;
  const rowIds = transaction.operations.map((operation) => (operation.args as { rowId?: string } | undefined)?.rowId ?? operation.pointer.id);
  return withLocalLabels(db, tableId, [...new Set(rowIds)].slice(0, labelledRows), transaction.labels ?? null);
}

/** `labels` with the names this device has of the table and its rows. */
function withLocalLabels(db: UserDb, tableId: string, rowIds: string[], labels: ChangeLabels | null): ChangeLabels {
  const table = firstRow(db, "SELECT text FROM blocks WHERE user_id = ? AND id = ?", [db.user, tableId]);
  const titles = rows(
    db,
    "SELECT row_id, title FROM kept_table_rows WHERE user_id = ? AND table_id = ? AND row_id IN (SELECT value FROM json_each(?))",
    [db.user, tableId, serializeJson(rowIds)],
  ).flatMap((row) => (row.title === null ? [] : [[String(row.row_id), String(row.title)]]));
  return {
    ...labels,
    ...(table?.text ? { table: String(table.text) } : {}),
    rows: { ...labels?.rows, ...(Object.fromEntries(titles) as Record<string, string>) },
  };
}

/** Blocks with changes the server hasn't confirmed: their local rows stay. */
function unsentBlockIds(db: UserDb, workspaceId: string): Set<string> {
  return new Set(
    rows(db, "SELECT block_id FROM local_bases WHERE user_id = ? AND workspace_id = ?", [db.user, workspaceId]).map((row) => String(row.block_id)),
  );
}

/** How many of the pages opened last stay current on this device, besides those kept offline. */
const recentlyOpenedKept = 30;

const pageTypes = ["page", "table", "conversation", "agent", "app"];

function keptPageIds(db: UserDb, workspaceId: string): string[] {
  return rows(
    db,
    `SELECT page_block_id FROM local_pages WHERE user_id = ? AND workspace_id = ? AND offline_enabled = 1
     UNION
     SELECT page_block_id FROM (
       SELECT page_block_id FROM local_pages WHERE user_id = ? AND workspace_id = ? ORDER BY last_opened_at DESC LIMIT ?
     )`,
    [db.user, workspaceId, db.user, workspaceId, recentlyOpenedKept],
  ).map((row) => String(row.page_block_id));
}

/** The page `blockId` is or is in, walking up its parents. */
function pageAbove(db: UserDb, blockId: SqlValue): string | null {
  let id = blockId === null ? null : String(blockId);
  for (let depth = 0; id && depth < 64; depth += 1) {
    const block = firstRow(db, "SELECT parent_id, type FROM blocks WHERE user_id = ? AND id = ?", [db.user, id]);
    if (!block) return null;
    if (pageTypes.includes(String(block.type))) return id;
    id = block.parent_id === null ? null : String(block.parent_id);
  }
  return null;
}

function inTransaction(db: SqlDatabase, run: () => void): void {
  db.run("BEGIN");
  try {
    run();
    db.run("COMMIT");
  } catch (error) {
    db.run("ROLLBACK");
    throw error;
  }
}

/** The fields a view's filter and order use. */
function queryFieldIds(query: TableQuery): string[] {
  const ids: string[] = (query.orderBy ?? []).map((order) => order.fieldId);
  const visit = (filter: TableQuery["filter"]) => {
    if (!filter) return;
    if ("conditions" in filter) filter.conditions.forEach(visit);
    else ids.push(filter.fieldId);
  };
  visit(query.filter);
  return [...new Set(ids)];
}

// Rows per transaction while storing a table: a call from the page waits for one at most.
const tableRowsPerStep = 500;
// Rows per insert statement.
const tableRowsPerInsert = 100;

/** Lets the calls waiting for the database run (`localDb.worker.ts` answers them as they come). */
function yieldToCalls(): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, 0));
}

function tableSyncState(db: UserDb, tableId: string): TableSyncState | null {
  const row = firstRow(db, "SELECT cursor, load_after, complete FROM kept_tables WHERE user_id = ? AND table_id = ?", [db.user, tableId]);
  return row
    ? {
        cursor: row.cursor === null ? null : String(row.cursor),
        loadAfter: row.load_after === null ? null : String(row.load_after),
        complete: Number(row.complete) === 1,
      }
    : null;
}

// The response is read and parsed here, in the worker, so the page's thread never handles it.
async function syncTableStep(
  db: UserDb,
  workspaceId: string,
  tableId: string,
  tableUrl: string,
  token: string | null,
): Promise<TableSyncStep> {
  const state = tableSyncState(db, tableId);
  const url = new URL(state?.complete ? `${tableUrl}/changes` : `${tableUrl}/sync`);
  if (state?.complete) url.searchParams.set("cursor", state.cursor ?? "");
  else if (state?.loadAfter) url.searchParams.set("after", state.loadAfter);

  let response: Response;
  try {
    response = await fetch(url, { headers: token ? { authorization: `Bearer ${token}` } : {} });
  } catch {
    return { status: 0, again: false, changed: false };
  }
  if (!response.ok) return { status: response.status, again: false, changed: false };

  if (!state?.complete) {
    const part = (await response.json()) as TableLoadPart;
    await saveTablePart(db, workspaceId, part);
    // The next part, or once loaded, the changes made meanwhile.
    return { status: response.status, again: true, changed: !part.hasMore };
  }

  const changes = (await response.json()) as TableChanges & { reload: boolean };
  if (changes.reload) {
    await deleteTableRows(db, tableId);
    db.run("DELETE FROM kept_tables WHERE user_id = ? AND table_id = ?", [db.user, tableId]);
    return { status: response.status, again: true, changed: false };
  }
  await applyTableChanges(db, changes);
  const structural = changes.rows.length + changes.removed.length + changes.positions.length > 0 || Boolean(changes.fields);
  const changed = structural || changes.cells.length > 0;
  return {
    status: response.status,
    again: false,
    changed,
    cellsOnly: structural ? null : changes.cells.map((entry) => entry.n),
  };
}

// A part's rows go in steps; the place to load the next part from comes last, so a part cut
// short is loaded again.
async function saveTablePart(db: UserDb, workspaceId: string, part: TableLoadPart): Promise<void> {
  if (part.fields) {
    await deleteTableRows(db, part.tableId);
    db.run(
      `INSERT OR REPLACE INTO kept_tables (user_id, table_id, workspace_id, cursor, fields_json)
       VALUES (?, ?, ?, ?, ?)`,
      [db.user, part.tableId, workspaceId, part.cursor ?? null, serializeJson(part.fields)],
    );
  }
  await saveTableRows(db, part.tableId, part);
  inTransaction(db, () => {
    for (const [viewId, rowId, rank] of part.positions) {
      db.run("INSERT OR REPLACE INTO kept_view_positions (user_id, view_id, row_id, table_id, rank) VALUES (?, ?, ?, ?, ?)", [
        db.user,
        viewId,
        rowId,
        part.tableId,
        rank,
      ]);
    }
    savePeople(db, part.tableId, part.people);
    saveSettings(db, part.tableId, part);
    db.run("UPDATE kept_tables SET load_after = ?, complete = ? WHERE user_id = ? AND table_id = ?", [part.after, part.hasMore ? 0 : 1, db.user, part.tableId]);
  });
}

// In steps as well; applying changes twice does no harm, so the cursor moves on last.
async function applyTableChanges(db: UserDb, changes: TableChanges): Promise<void> {
  // The server's changes apply to its rows; the outbox's go on top again afterwards.
  inTransaction(db, () => restoreKeptTableBases(db, changes.tableId));
  await saveTableRows(db, changes.tableId, changes);

  const writes: Array<() => void> = [];
  for (const { n, rows: cells } of changes.cells) {
    const path = `$."${n}"`;
    for (const [rowId, value] of cells) {
      writes.push(() =>
        value === null || value === undefined
          ? db.run("UPDATE kept_table_rows SET cells_json = json_remove(cells_json, ?) WHERE user_id = ? AND table_id = ? AND row_id = ?", [
              path,
              db.user,
              changes.tableId,
              rowId,
            ])
          : db.run("UPDATE kept_table_rows SET cells_json = json_set(cells_json, ?, json(?)) WHERE user_id = ? AND table_id = ? AND row_id = ?", [
              path,
              serializeJson(value),
              db.user,
              changes.tableId,
              rowId,
            ]),
      );
    }
  }
  for (const { view, rows: moved } of changes.positions) {
    for (const [rowId, rank] of moved) {
      writes.push(() =>
        rank === null
          ? db.run("DELETE FROM kept_view_positions WHERE user_id = ? AND view_id = ? AND row_id = ?", [db.user, view, rowId])
          : db.run("INSERT OR REPLACE INTO kept_view_positions (user_id, view_id, row_id, table_id, rank) VALUES (?, ?, ?, ?, ?)", [
              db.user,
              view,
              rowId,
              changes.tableId,
              rank,
            ]),
      );
    }
  }
  for (const rowId of changes.removed) {
    writes.push(() => db.run("DELETE FROM kept_table_rows WHERE user_id = ? AND table_id = ? AND row_id = ?", [db.user, changes.tableId, rowId]));
    writes.push(() => db.run("DELETE FROM kept_view_positions WHERE user_id = ? AND table_id = ? AND row_id = ?", [db.user, changes.tableId, rowId]));
  }
  for (let start = 0; start < writes.length; start += tableRowsPerStep) {
    inTransaction(db, () => writes.slice(start, start + tableRowsPerStep).forEach((write) => write()));
    await yieldToCalls();
  }

  inTransaction(db, () => {
    savePeople(db, changes.tableId, changes.people);
    saveSettings(db, changes.tableId, changes);
    if (changes.fields) {
      db.run("UPDATE kept_tables SET fields_json = ? WHERE user_id = ? AND table_id = ?", [serializeJson(changes.fields), db.user, changes.tableId]);
    }
    db.run("UPDATE kept_tables SET cursor = ? WHERE user_id = ? AND table_id = ?", [changes.cursor, db.user, changes.tableId]);
  });
}

async function saveTableRows(db: UserDb, tableId: string, part: TableRows): Promise<void> {
  for (let start = 0; start < part.rows.length; start += tableRowsPerStep) {
    const step = part.rows.slice(start, start + tableRowsPerStep);
    inTransaction(db, () => {
      for (let at = 0; at < step.length; at += tableRowsPerInsert) {
        const chunk = step.slice(at, at + tableRowsPerInsert);
        db.run(
          `INSERT OR REPLACE INTO kept_table_rows
             (user_id, table_id, row_id, rank, title, created_at, created_by, updated_at, updated_by, unique_number, cells_json)
           VALUES ${chunk.map(() => "(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)").join(", ")}`,
          chunk.flatMap(([id, rank, title, createdAt, createdBy, updatedAt, updatedBy, uniqueNumber, cells]) => [
            db.user,
            tableId,
            id,
            rank,
            title,
            createdAt,
            createdBy,
            updatedAt,
            updatedBy,
            uniqueNumber,
            serializeJson(cells),
          ]),
        );
      }
    });
    await yieldToCalls();
  }
}

async function deleteTableRows(db: UserDb, tableId: string): Promise<void> {
  db.run("DELETE FROM kept_table_bases WHERE user_id = ? AND table_id = ?", [db.user, tableId]);
  db.run("DELETE FROM kept_view_position_bases WHERE user_id = ? AND table_id = ?", [db.user, tableId]);
  db.run("DELETE FROM kept_view_positions WHERE user_id = ? AND table_id = ?", [db.user, tableId]);
  db.run("DELETE FROM kept_table_view_settings WHERE user_id = ? AND table_id = ?", [db.user, tableId]);
  while (firstRow(db, "SELECT 1 FROM kept_table_rows WHERE user_id = ? AND table_id = ? LIMIT 1", [db.user, tableId])) {
    db.run("DELETE FROM kept_table_rows WHERE rowid IN (SELECT rowid FROM kept_table_rows WHERE user_id = ? AND table_id = ? LIMIT 5000)", [db.user, tableId]);
    await yieldToCalls();
  }
}

function keptTableIdsOf(operations: Operation[]): string[] {
  const ids = new Set<string>();
  for (const operation of operations) {
    const args = operation.args as Record<string, unknown> | undefined;
    if (!args) continue;
    for (const key of ["tableId", "sourceTableId", "targetTableId"]) {
      const value = args[key];
      if (typeof value === "string" && value) ids.add(value);
    }
  }
  return [...ids];
}

// The table changes the outbox applies to a kept table's rows before the server has them.
const keptTableCommands = new Set([
  "setTableCell",
  "addTableRelation",
  "removeTableRelation",
  "createTableRow",
  "deleteTableRow",
  "reorderTableRow",
  "moveTableRow",
  "duplicateTableRow",
  "restoreTableRow",
]);
const keptRowColumns = ["rank", "title", "created_at", "created_by", "updated_at", "updated_by", "unique_number", "cells_json"] as const;
const LOCAL_RANK_STEP = 1024;

function snapshotKeptRowBase(db: UserDb, tableId: string, rowId: string): void {
  const key = [db.user, tableId, rowId];
  db.run(
    `INSERT OR IGNORE INTO kept_table_bases (user_id, table_id, row_id, row_json)
     VALUES (?, ?, ?, (SELECT json_array(${keptRowColumns.join(", ")}) FROM kept_table_rows WHERE user_id = ? AND table_id = ? AND row_id = ?))`,
    [...key, ...key],
  );
}

function snapshotKeptViewPositionBase(db: UserDb, tableId: string, viewId: string, rowId: string): void {
  db.run(
    `INSERT OR IGNORE INTO kept_view_position_bases (user_id, table_id, view_id, row_id, rank)
     VALUES (?, ?, ?, ?, (SELECT rank FROM kept_view_positions WHERE user_id = ? AND view_id = ? AND row_id = ?))`,
    [db.user, tableId, viewId, rowId, db.user, viewId, rowId],
  );
}

/**
 * Computes an integer rank placing `movingRowId` immediately before `beforeRowId` (or at the end
 * when `beforeRowId` is null/absent), re-spacing neighbors if no integer gap remains.
 */
function computeLocalRankBefore(
  db: UserDb,
  tableId: string,
  viewId: string | null,
  movingRowId: string,
  beforeRowId: string | null,
): number {
  const ordered = viewId
    ? rows(
        db,
        `SELECT r.row_id, COALESCE(p.rank, r.rank, 0) AS eff_rank
         FROM kept_table_rows r
         LEFT JOIN kept_view_positions p ON p.user_id = r.user_id AND p.view_id = ? AND p.row_id = r.row_id
         WHERE r.user_id = ? AND r.table_id = ? AND r.row_id != ?
         ORDER BY COALESCE(p.rank, r.rank) ASC NULLS LAST, r.row_id ASC`,
        [viewId, db.user, tableId, movingRowId],
      )
    : rows(
        db,
        `SELECT row_id, COALESCE(rank, 0) AS eff_rank
         FROM kept_table_rows
         WHERE user_id = ? AND table_id = ? AND row_id != ?
         ORDER BY rank ASC NULLS LAST, row_id ASC`,
        [db.user, tableId, movingRowId],
      );

  if (ordered.length === 0) return LOCAL_RANK_STEP;
  const targetIdx = beforeRowId ? ordered.findIndex((item) => String(item.row_id) === beforeRowId) : -1;
  if (targetIdx === -1) return Number(ordered[ordered.length - 1].eff_rank) + LOCAL_RANK_STEP;
  if (targetIdx === 0) return Number(ordered[0].eff_rank) - LOCAL_RANK_STEP;

  const prevRank = Number(ordered[targetIdx - 1].eff_rank);
  const nextRank = Number(ordered[targetIdx].eff_rank);
  if (nextRank - prevRank > 1) return Math.floor((prevRank + nextRank) / 2);

  // No integer gap between neighbors: re-space rows cleanly while snapshotting bases first.
  for (let i = 0; i < ordered.length; i += 1) {
    const id = String(ordered[i].row_id);
    const spacedRank = (i + 1) * LOCAL_RANK_STEP;
    if (viewId) {
      snapshotKeptViewPositionBase(db, tableId, viewId, id);
      db.run("INSERT OR REPLACE INTO kept_view_positions (user_id, view_id, row_id, table_id, rank) VALUES (?, ?, ?, ?, ?)", [
        db.user,
        viewId,
        id,
        tableId,
        spacedRank,
      ]);
    } else {
      snapshotKeptRowBase(db, tableId, id);
      db.run("UPDATE kept_table_rows SET rank = ? WHERE user_id = ? AND table_id = ? AND row_id = ?", [spacedRank, db.user, tableId, id]);
    }
  }
  return targetIdx * LOCAL_RANK_STEP + Math.floor(LOCAL_RANK_STEP / 2);
}

/**
 * Applies `operations` of the transaction `actorId` made at `at` to the complete kept tables
 * among `tableIds` (all when omitted), remembering each row as it was first (`kept_table_bases`).
 * Returns the tables it changed, each with the numbers of the fields whose cells changed, or `null`
 * when rows came, went or moved.
 */
function applyKeptTableOperations(db: UserDb, operations: Operation[], actorId: string, at: string, tableIds?: Set<string>): Map<string, Set<number> | null> {
  const changed = new Map<string, Set<number> | null>();
  const fieldsByTable = new Map<string, Map<string, KeptField> | null>();
  const fieldsOf = (tableId: string) => {
    if (!fieldsByTable.has(tableId)) {
      const kept = firstRow(db, "SELECT fields_json FROM kept_tables WHERE user_id = ? AND table_id = ? AND complete = 1", [db.user, tableId]);
      fieldsByTable.set(tableId, kept ? new Map(parseJson<KeptField[]>(String(kept.fields_json)).map((field) => [field.id, field])) : null);
    }
    return fieldsByTable.get(tableId) ?? null;
  };

  for (const operation of operations) {
    if (!keptTableCommands.has(operation.command)) continue;
    const args = (operation.args ?? {}) as Record<string, unknown>;

    if (operation.command === "moveTableRow") {
      const rowId = operation.pointer.id;
      const sourceTableId = typeof args.sourceTableId === "string" ? args.sourceTableId : null;
      const targetTableId = typeof args.targetTableId === "string" ? args.targetTableId : null;
      const beforeRowId = typeof args.beforeRowId === "string" && args.beforeRowId ? args.beforeRowId : null;
      if (!rowId || !sourceTableId || !targetTableId || sourceTableId === targetTableId) continue;

      const sourceRow = firstRow(db, "SELECT title FROM kept_table_rows WHERE user_id = ? AND table_id = ? AND row_id = ?", [db.user, sourceTableId, rowId]);
      const blockRow = sourceRow ? null : firstRow(db, "SELECT text FROM blocks WHERE user_id = ? AND id = ?", [db.user, rowId]);
      const title = sourceRow ? (sourceRow.title === null ? null : String(sourceRow.title)) : blockRow?.text ? String(blockRow.text) : null;

      if ((!tableIds || tableIds.has(sourceTableId)) && fieldsOf(sourceTableId)) {
        snapshotKeptRowBase(db, sourceTableId, rowId);
        for (const pos of rows(db, "SELECT view_id FROM kept_view_positions WHERE user_id = ? AND table_id = ? AND row_id = ?", [db.user, sourceTableId, rowId])) {
          snapshotKeptViewPositionBase(db, sourceTableId, String(pos.view_id), rowId);
        }
        db.run("DELETE FROM kept_view_positions WHERE user_id = ? AND table_id = ? AND row_id = ?", [db.user, sourceTableId, rowId]);
        db.run("DELETE FROM kept_table_rows WHERE user_id = ? AND table_id = ? AND row_id = ?", [db.user, sourceTableId, rowId]);
        changed.set(sourceTableId, null);
      }

      if ((!tableIds || tableIds.has(targetTableId)) && fieldsOf(targetTableId)) {
        snapshotKeptRowBase(db, targetTableId, rowId);
        const rank = computeLocalRankBefore(db, targetTableId, null, rowId, beforeRowId);
        db.run(
          `INSERT OR REPLACE INTO kept_table_rows
             (user_id, table_id, row_id, rank, title, created_at, created_by, updated_at, updated_by, unique_number, cells_json)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, '{}')`,
          [db.user, targetTableId, rowId, rank, title, at, actorId, at, actorId],
        );
        changed.set(targetTableId, null);
      }
      continue;
    }

    const tableId = typeof args.tableId === "string" ? args.tableId : null;
    if (!tableId || (tableIds && !tableIds.has(tableId))) continue;
    const fields = fieldsOf(tableId);
    if (!fields) continue;

    const pointerCommands = new Set(["createTableRow", "deleteTableRow", "reorderTableRow", "duplicateTableRow", "restoreTableRow"]);
    const rowId = pointerCommands.has(operation.command) ? operation.pointer.id : args.rowId;
    if (typeof rowId !== "string") continue;
    const key = [db.user, tableId, rowId];

    if (operation.command === "reorderTableRow") {
      const existing = firstRow(db, "SELECT 1 FROM kept_table_rows WHERE user_id = ? AND table_id = ? AND row_id = ?", key);
      if (!existing) continue;
      const viewId = typeof args.viewId === "string" && args.viewId ? args.viewId : null;
      const beforeRowId = typeof args.beforeRowId === "string" && args.beforeRowId ? args.beforeRowId : null;
      const rank = computeLocalRankBefore(db, tableId, viewId, rowId, beforeRowId);
      if (viewId) {
        snapshotKeptViewPositionBase(db, tableId, viewId, rowId);
        db.run("INSERT OR REPLACE INTO kept_view_positions (user_id, view_id, row_id, table_id, rank) VALUES (?, ?, ?, ?, ?)", [
          db.user,
          viewId,
          rowId,
          tableId,
          rank,
        ]);
      } else {
        snapshotKeptRowBase(db, tableId, rowId);
        db.run("UPDATE kept_table_rows SET rank = ?, updated_at = ?, updated_by = ? WHERE user_id = ? AND table_id = ? AND row_id = ?", [
          rank,
          at,
          actorId,
          ...key,
        ]);
      }
      changed.set(tableId, null);
      continue;
    }

    if (operation.command === "duplicateTableRow") {
      const sourceRowId = typeof args.sourceRowId === "string" ? args.sourceRowId : null;
      if (!sourceRowId) continue;
      const source = firstRow(db, "SELECT title, cells_json FROM kept_table_rows WHERE user_id = ? AND table_id = ? AND row_id = ?", [
        db.user,
        tableId,
        sourceRowId,
      ]);
      if (!source) continue;
      snapshotKeptRowBase(db, tableId, rowId);
      const beforeRowId = typeof args.beforeRowId === "string" && args.beforeRowId ? args.beforeRowId : null;
      const rank = computeLocalRankBefore(db, tableId, null, rowId, beforeRowId);
      db.run(
        `INSERT OR IGNORE INTO kept_table_rows
           (user_id, table_id, row_id, rank, title, created_at, created_by, updated_at, updated_by, unique_number, cells_json)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?)`,
        [db.user, tableId, rowId, rank, source.title, at, actorId, at, actorId, String(source.cells_json)],
      );
      changed.set(tableId, null);
      continue;
    }

    if (operation.command === "restoreTableRow") {
      const beforeRowId = typeof args.beforeRowId === "string" && args.beforeRowId ? args.beforeRowId : null;
      const savedBase = firstRow(db, "SELECT row_json FROM kept_table_bases WHERE user_id = ? AND table_id = ? AND row_id = ?", key);
      if (savedBase && savedBase.row_json !== null) {
        db.run(
          `INSERT OR REPLACE INTO kept_table_rows (user_id, table_id, row_id, ${keptRowColumns.join(", ")})
           VALUES (?, ?, ?, ${keptRowColumns.map(() => "?").join(", ")})`,
          [...key, ...parseJson<SqlValue[]>(String(savedBase.row_json))],
        );
        if (beforeRowId) {
          const rank = computeLocalRankBefore(db, tableId, null, rowId, beforeRowId);
          db.run("UPDATE kept_table_rows SET rank = ?, updated_at = ?, updated_by = ? WHERE user_id = ? AND table_id = ? AND row_id = ?", [
            rank,
            at,
            actorId,
            ...key,
          ]);
        }
      } else {
        snapshotKeptRowBase(db, tableId, rowId);
        const blockRow = firstRow(db, "SELECT text FROM blocks WHERE user_id = ? AND id = ?", [db.user, rowId]);
        const title = blockRow?.text ? String(blockRow.text) : null;
        const rank = computeLocalRankBefore(db, tableId, null, rowId, beforeRowId);
        db.run(
          `INSERT OR IGNORE INTO kept_table_rows
             (user_id, table_id, row_id, rank, title, created_at, created_by, updated_at, updated_by, unique_number, cells_json)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, '{}')`,
          [db.user, tableId, rowId, rank, title, at, actorId, at, actorId],
        );
      }
      changed.set(tableId, null);
      continue;
    }

    snapshotKeptRowBase(db, tableId, rowId);

    if (operation.command === "createTableRow") {
      db.run(
        `INSERT OR IGNORE INTO kept_table_rows (user_id, table_id, row_id, rank, created_at, created_by, updated_at, updated_by, cells_json)
         VALUES (?, ?, ?, (SELECT COALESCE(MAX(rank), 0) + 1 FROM kept_table_rows WHERE user_id = ? AND table_id = ?), ?, ?, ?, ?, '{}')`,
        [...key, db.user, tableId, at, actorId, at, actorId],
      );
    } else if (operation.command === "deleteTableRow") {
      // Its places in views stay, for when the server keeps it after all.
      db.run("DELETE FROM kept_table_rows WHERE user_id = ? AND table_id = ? AND row_id = ?", key);
    } else {
      const field = typeof args.fieldId === "string" ? fields.get(args.fieldId) : undefined;
      if (!field) continue;
      const path = `$."${field.n}"`;
      let value: unknown = args.value;
      if (operation.command !== "setTableCell") {
        const current = firstRow(db, "SELECT json_extract(cells_json, ?) AS ids FROM kept_table_rows WHERE user_id = ? AND table_id = ? AND row_id = ?", [path, ...key]);
        const ids = current?.ids ? parseJson<unknown[]>(String(current.ids)).filter((id) => id !== args.targetRowId) : [];
        value = operation.command === "removeTableRelation" ? ids : field.config?.cardinality === "one" ? [args.targetRowId] : [...ids, args.targetRowId];
      }
      const empty = value === null || value === undefined || value === "" || (Array.isArray(value) && value.length === 0);
      if (field.type === "title") {
        db.run("UPDATE kept_table_rows SET title = ? WHERE user_id = ? AND table_id = ? AND row_id = ?", [empty ? null : String(value), ...key]);
      } else if (empty) {
        db.run("UPDATE kept_table_rows SET cells_json = json_remove(cells_json, ?) WHERE user_id = ? AND table_id = ? AND row_id = ?", [path, ...key]);
      } else {
        db.run("UPDATE kept_table_rows SET cells_json = json_set(cells_json, ?, json(?)) WHERE user_id = ? AND table_id = ? AND row_id = ?", [
          path,
          serializeJson(value),
          ...key,
        ]);
      }
      db.run("UPDATE kept_table_rows SET updated_at = ?, updated_by = ? WHERE user_id = ? AND table_id = ? AND row_id = ?", [at, actorId, ...key]);
      if (changed.get(tableId) !== null) {
        const numbers = changed.get(tableId) ?? new Set<number>();
        numbers.add(field.n);
        // The edit sets the row's `updated_at`, which these show.
        for (const other of fields.values()) if (other.type === "last_edited_time") numbers.add(other.n);
        changed.set(tableId, numbers);
      }
      continue;
    }
    changed.set(tableId, null);
  }
  return changed;
}

/** The rows with changes the server didn't send, as they are now. */
function locallyChangedRows(db: UserDb, tableId: string): Map<string, string | null> {
  const ids = rows(db, "SELECT row_id FROM kept_table_bases WHERE user_id = ? AND table_id = ?", [db.user, tableId]).map((row) => String(row.row_id));
  return keptRowContents(db, tableId, ids);
}

/** What the rows hold, as text to compare; `null` for those that aren't there. */
function keptRowContents(db: UserDb, tableId: string, rowIds: string[]): Map<string, string | null> {
  const contents = new Map<string, string | null>(rowIds.map((id) => [id, null]));
  if (rowIds.length === 0) return contents;
  for (const row of rows(
    db,
    `SELECT row_id, json_array(rank, title, cells_json) AS content FROM kept_table_rows
     WHERE user_id = ? AND table_id = ? AND row_id IN (SELECT value FROM json_each(?))`,
    [db.user, tableId, serializeJson(rowIds)],
  )) {
    contents.set(String(row.row_id), String(row.content));
  }
  return contents;
}

/** Puts the table's rows and view positions back as the server last sent them. */
function restoreKeptTableBases(db: UserDb, tableId: string): void {
  for (const base of rows(db, "SELECT row_id, row_json FROM kept_table_bases WHERE user_id = ? AND table_id = ?", [db.user, tableId])) {
    const key = [db.user, tableId, String(base.row_id)];
    if (base.row_json === null) {
      db.run("DELETE FROM kept_table_rows WHERE user_id = ? AND table_id = ? AND row_id = ?", key);
      continue;
    }
    db.run(
      `INSERT OR REPLACE INTO kept_table_rows (user_id, table_id, row_id, ${keptRowColumns.join(", ")})
       VALUES (?, ?, ?, ${keptRowColumns.map(() => "?").join(", ")})`,
      [...key, ...parseJson<SqlValue[]>(String(base.row_json))],
    );
  }
  db.run("DELETE FROM kept_table_bases WHERE user_id = ? AND table_id = ?", [db.user, tableId]);

  for (const pos of rows(db, "SELECT view_id, row_id, rank FROM kept_view_position_bases WHERE user_id = ? AND table_id = ?", [db.user, tableId])) {
    if (pos.rank === null) {
      db.run("DELETE FROM kept_view_positions WHERE user_id = ? AND view_id = ? AND row_id = ?", [db.user, String(pos.view_id), String(pos.row_id)]);
    } else {
      db.run("INSERT OR REPLACE INTO kept_view_positions (user_id, view_id, row_id, table_id, rank) VALUES (?, ?, ?, ?, ?)", [
        db.user,
        String(pos.view_id),
        String(pos.row_id),
        tableId,
        Number(pos.rank),
      ]);
    }
  }
  db.run("DELETE FROM kept_view_position_bases WHERE user_id = ? AND table_id = ?", [db.user, tableId]);
}

/** Applies the table's changes still in the outbox on top of the rows the server sent. */
function reapplyUnsentTableOperations(db: UserDb, tableId: string): boolean {
  const kept = firstRow(db, "SELECT workspace_id FROM kept_tables WHERE user_id = ? AND table_id = ? AND complete = 1", [db.user, tableId]);
  if (!kept) return false;
  const unsent = rows(
    db,
    `SELECT * FROM outbox_transactions WHERE actor_id = ? AND workspace_id = ? AND status IN ('pending', 'failed', 'held', 'kept')
     ORDER BY rowid`,
    [db.user, String(kept.workspace_id)],
  ).map(deserializeOutbox);
  let changed = false;
  for (const transaction of unsent) {
    const tables = applyKeptTableOperations(db, transaction.operations as Operation[], transaction.actorId, transaction.clientCreatedAt, new Set([tableId]));
    changed ||= tables.size > 0;
  }
  return changed;
}

function saveSettings(db: UserDb, tableId: string, settings: TableSettings): void {
  if (!settings.viewFilters) return;
  db.run("INSERT OR REPLACE INTO kept_table_view_settings (user_id, table_id, view_filters_json, task_source_json) VALUES (?, ?, ?, ?)", [
    db.user,
    tableId,
    serializeJson(settings.viewFilters),
    serializeJson(settings.taskSource ?? null),
  ]);
}

function savePeople(db: UserDb, tableId: string, people: Array<{ id: string }>): void {
  if (people.length === 0) return;
  const row = firstRow(db, "SELECT people_json FROM kept_tables WHERE user_id = ? AND table_id = ?", [db.user, tableId]);
  const known = parseJson<Record<string, unknown>>(String(row?.people_json ?? "{}"));
  for (const person of people) known[person.id] = person;
  db.run("UPDATE kept_tables SET people_json = ? WHERE user_id = ? AND table_id = ?", [serializeJson(known), db.user, tableId]);
}

/** Whether the block is in the page's content: its parents lead there without crossing another page. */
function inPage(db: UserDb, block: StoredBlock, pageBlockId: string): boolean {
  let parentId = block.parentId;
  for (let depth = 0; parentId && depth < 64; depth += 1) {
    if (parentId === pageBlockId) return true;
    const parent = firstRow(db, "SELECT parent_id, type, alive FROM blocks WHERE user_id = ? AND id = ?", [db.user, parentId]);
    if (!parent || Number(parent.alive) !== 1 || pageTypes.includes(String(parent.type))) return false;
    parentId = parent.parent_id === null ? null : String(parent.parent_id);
  }
  return false;
}

/** The workspace's pages that are part of its structure: not table rows (`Backend.PageSync`). */
function structurePageIds(db: UserDb, workspaceId: string): string[] {
  return rows(
    db,
    `SELECT b.id FROM blocks b
     LEFT JOIN blocks parent ON parent.user_id = b.user_id AND parent.id = b.parent_id
     WHERE b.user_id = ? AND b.workspace_id = ? AND b.type IN ('page', 'database', 'table_view', 'conversation', 'agent', 'app')
       AND COALESCE(parent.type, '') <> 'table'`,
    [db.user, workspaceId],
  ).map((row) => String(row.id));
}

/**
 * Deletes a page and its content (its blocks down to, not into, child pages) from this device,
 * except blocks with changes not sent yet.
 */
function deletePage(db: UserDb, workspaceId: string, pageId: string, unsent: Set<string>): void {
  const content = rows(
    db,
    `WITH RECURSIVE content(id, type) AS (
       SELECT id, type FROM blocks WHERE user_id = ? AND workspace_id = ? AND parent_id = ?
       UNION ALL
       SELECT b.id, b.type FROM blocks b JOIN content c ON b.parent_id = c.id
       WHERE b.user_id = ? AND b.workspace_id = ? AND c.type NOT IN ('page', 'database', 'conversation', 'agent', 'app')
     )
     SELECT id, type FROM content`,
    [db.user, workspaceId, pageId, db.user, workspaceId],
  )
    .filter((row) => !pageTypes.includes(String(row.type)))
    .map((row) => String(row.id));

  for (const id of [pageId, ...content]) {
    if (!unsent.has(id)) db.run("DELETE FROM blocks WHERE user_id = ? AND id = ? AND workspace_id = ?", [db.user, id, workspaceId]);
  }
  db.run("DELETE FROM page_versions WHERE user_id = ? AND page_id = ?", [db.user, pageId]);
}

/** Without `textState` the stored one stays. */
function upsertBlock(db: UserDb, block: StoredBlock, textState: Uint8Array | null = null): void {
  db.run(
    `INSERT INTO blocks (
      user_id,
      id,
      workspace_id,
      space_id,
      permission_mode,
      type,
      alive,
      parent_id,
      children_json,
      properties_json,
      text_state,
      text,
      text_spans_json,
      updated_by,
      updated_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(user_id, id) DO UPDATE SET
      workspace_id = excluded.workspace_id,
      space_id = excluded.space_id,
      permission_mode = excluded.permission_mode,
      type = excluded.type,
      alive = excluded.alive,
      parent_id = excluded.parent_id,
      children_json = excluded.children_json,
      properties_json = excluded.properties_json,
      text_state = COALESCE(excluded.text_state, blocks.text_state),
      text = excluded.text,
      text_spans_json = excluded.text_spans_json,
      updated_by = excluded.updated_by,
      updated_at = excluded.updated_at`,
    [
      db.user,
      block.id,
      block.workspaceId,
      block.spaceId,
      block.permissionMode ?? "inherit",
      block.type,
      block.alive ? 1 : 0,
      block.parentId,
      serializeJson(block.children),
      serializeJson(block.properties),
      textState,
      block.text,
      serializeJson(block.textSpans),
      block.updatedBy ?? null,
      block.updatedAt ?? null,
    ],
  );
}

/** Stores a block's text state with the text and spans rendered from it. */
function putText(db: UserDb, blockId: string, state: Uint8Array, text: string, spans: unknown): void {
  db.run("UPDATE blocks SET text_state = ?, text = ?, text_spans_json = ? WHERE user_id = ? AND id = ?", [
    state,
    text,
    serializeJson(spans),
    db.user,
    blockId,
  ]);
}

function base64Bytes(encoded: string): Uint8Array {
  const decoded = atob(encoded);
  const bytes = new Uint8Array(decoded.length);
  for (let index = 0; index < decoded.length; index += 1) bytes[index] = decoded.charCodeAt(index);
  return bytes;
}

function saveSnapshot(db: UserDb, snapshot: LocalSnapshot): void {
  // Blocks stay: the page sync (`pageSync.ts`) keeps them current and removes what goes.
  // Snapshots don't carry text states; the stored ones stay too.
  upsertWorkspace(db, snapshot.workspace);
  upsertActor(db, snapshot.workspace.id, snapshot.actor);

  db.run("INSERT OR REPLACE INTO meta (user_id, key, value) VALUES (?, ?, ?)", [db.user, "root_block_id", snapshot.root.id]);

  for (const block of [snapshot.root, ...snapshot.blocks]) upsertBlock(db, block);
  reapplyPendingTransactions(db, snapshot.workspace.id);
}

function saveClientInfo(db: UserDb, info: ClientInfo, token: string): void {
  const now = new Date().toISOString();
  // The account signing in: its rows, whoever called.
  const own: UserDb = { run: db.run, exec: db.exec, user: info.activeWorkspaceUserId };
  db.run("BEGIN");
  try {
    upsertUser(own, info.workspaceUser);
    upsertWorkspace(own, info.workspace);

    db.run("UPDATE account_sessions SET active = 0");
    db.run(
      `INSERT INTO account_sessions (
        workspace_user_id,
        token,
        active,
        updated_at
      ) VALUES (?, ?, 1, ?)
      ON CONFLICT(workspace_user_id) DO UPDATE SET
        token = excluded.token,
        active = 1,
        updated_at = excluded.updated_at`,
      [info.activeWorkspaceUserId, token, now],
    );
    db.run("COMMIT");
  } catch (error) {
    db.run("ROLLBACK");
    throw error;
  }
}

function saveSidebar(db: UserDb, response: SidebarResponse): void {
  db.run("BEGIN");
  try {
    const workspaceIds = new Set<string>();

    for (const section of response.sections) {
      workspaceIds.add(section.workspaceId);
      upsertSidebarSection(db, section);
      deleteMissingSidebarItems(
        db,
        section.id,
        new Set(section.items.map((item) => item.id)),
      );

      for (const item of section.items) {
        if (item.page) upsertBlock(db, item.page);
        upsertSidebarItem(db, item);
      }
    }
    if (response.layout) {
      for (const workspaceId of workspaceIds) saveSidebarLayout(db, workspaceId, response.layout);
    }
    for (const workspaceId of workspaceIds) reapplyPendingTransactions(db, workspaceId);
    db.run("COMMIT");
  } catch (error) {
    db.run("ROLLBACK");
    throw error;
  }
}

function loadSidebar(db: UserDb, workspaceId: string, userId: string): SidebarResponse {
  const sections = rows(
    db,
    `SELECT *
     FROM sidebar_sections
     WHERE user_id = ? AND workspace_id = ?
     ORDER BY rank, id`,
    [db.user, workspaceId],
  ).map((sectionRow) => {
    const section = deserializeSidebarSection(sectionRow);
    const orderBy = section.kind === "recent" ? "rank DESC, id" : "rank, id";
    const items = rows(
      db,
      `SELECT *
       FROM sidebar_items
       WHERE user_id = ? AND section_id = ?
       ORDER BY ${orderBy}`,
      [db.user, section.id],
    ).map((itemRow) => {
      const item = deserializeSidebarItem(itemRow);
      const page = firstRow(db, "SELECT * FROM blocks WHERE user_id = ? AND id = ?", [db.user, item.pageBlockId]);
      return page ? { ...item, page: deserializeBlock(page) } : item;
    });

    return { ...section, items };
  });

  const layout = firstRow(db, "SELECT value FROM meta WHERE user_id = ? AND key = ?", [db.user, sidebarLayoutKey(workspaceId)]);
  return { sections, layout: layout ? JSON.parse(String(layout.value)) as SidebarLayout : undefined };
}

const sidebarLayoutKey = (workspaceId: string) => `sidebar_layout:${workspaceId}`;

function saveSidebarLayout(db: UserDb, workspaceId: string, layout: SidebarLayout): void {
  db.run("INSERT OR REPLACE INTO meta (user_id, key, value) VALUES (?, ?, ?)", [db.user, sidebarLayoutKey(workspaceId), JSON.stringify(layout)]);
}

function applySidebarOperation(
  db: UserDb,
  workspaceId: string,
  userId: string,
  operation: Operation,
): void {
  switch (operation.command) {
    case "pageOpened":
      db.run(
        `INSERT INTO local_pages (
          user_id,
          page_block_id,
          workspace_id,
          offline_enabled,
          last_opened_at
        ) VALUES (?, ?, ?, 0, ?)
        ON CONFLICT(user_id, page_block_id) DO UPDATE SET
          workspace_id = excluded.workspace_id,
          last_opened_at = MAX(local_pages.last_opened_at, excluded.last_opened_at)`,
        [db.user, operation.pointer.id, workspaceId, operation.args.openedAt],
      );
      return;

    case "sidebarAddPrivatePage": {
      const now = new Date().toISOString();
      const section = ensureLocalSection(db, workspaceId, "private");
      db.run(
        `INSERT INTO sidebar_items (
          user_id,
          id,
          section_id,
          page_block_id,
          rank,
          added_at,
          updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(user_id, section_id, page_block_id) DO UPDATE SET
          rank = excluded.rank,
          updated_at = excluded.updated_at`,
        [db.user, operation.args.itemId, section.id, operation.args.pageBlockId, operation.args.rank, now, now],
      );
      return;
    }

    case "sidebarAddFavorite": {
      const now = new Date().toISOString();
      const section = ensureLocalSection(db, workspaceId, "favorites");
      db.run(
        `INSERT INTO sidebar_items (user_id, id, section_id, page_block_id, rank, added_at, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?)
         ON CONFLICT(user_id, section_id, page_block_id) DO UPDATE SET
           rank = excluded.rank,
           updated_at = excluded.updated_at`,
        [db.user, operation.args.itemId, section.id, operation.args.pageBlockId, operation.args.rank, now, now],
      );
      return;
    }

    case "sidebarSetLayout":
      saveSidebarLayout(db, workspaceId, operation.args);
      return;

    case "sidebarMoveItem":
      db.run("UPDATE sidebar_items SET rank = ?, updated_at = ? WHERE user_id = ? AND id = ?", [
        operation.args.rank,
        new Date().toISOString(),
        db.user,
        operation.args.itemId,
      ]);
      return;

    case "sidebarRemoveItem":
      db.run("DELETE FROM sidebar_items WHERE user_id = ? AND id = ?", [db.user, operation.args.itemId]);
      return;

    default:
      return;
  }
}

function ensureLocalSection(
  db: UserDb,
  workspaceId: string,
  kind: "private" | "favorites",
): { id: string } {
  const existing = firstRow(
    db,
    "SELECT id FROM sidebar_sections WHERE user_id = ? AND workspace_id = ? AND kind = ?",
    [db.user, workspaceId, kind],
  );
  if (existing) return { id: String(existing.id) };

  const id = crypto.randomUUID();
  db.run(
    `INSERT INTO sidebar_sections (
      id,
      workspace_id,
      user_id,
      kind,
      space_id,
      can_create,
      title,
      rank,
      collapsed,
      updated_at
    ) VALUES (?, ?, ?, ?, NULL, ?, ?, ?, 0, ?)`,
    [id, workspaceId, db.user, kind, kind === "private" ? 1 : 0, kind === "private" ? "Private" : "Favorites", kind === "private" ? "a0" : "a1", new Date().toISOString()],
  );
  return { id };
}

function upsertSidebarSection(db: UserDb, section: SidebarSection): void {
  db.run(
    `INSERT INTO sidebar_sections (
      id,
      workspace_id,
      user_id,
      kind,
      space_id,
      can_create,
      title,
      rank,
      collapsed,
      updated_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(user_id, id) DO UPDATE SET
      workspace_id = excluded.workspace_id,
      kind = excluded.kind,
      space_id = excluded.space_id,
      can_create = excluded.can_create,
      title = excluded.title,
      rank = excluded.rank,
      collapsed = excluded.collapsed,
      updated_at = excluded.updated_at`,
    [
      section.id,
      section.workspaceId,
      db.user,
      section.kind,
      section.spaceId ?? null,
      section.canCreate ? 1 : 0,
      section.title,
      section.rank,
      section.collapsed ? 1 : 0,
      section.updatedAt,
    ],
  );
}

function upsertSidebarItem(db: UserDb, item: SidebarSection["items"][number]): void {
  db.run(
    `INSERT INTO sidebar_items (
      user_id,
      id,
      section_id,
      page_block_id,
      rank,
      added_at,
      updated_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(user_id, id) DO UPDATE SET
      section_id = excluded.section_id,
      page_block_id = excluded.page_block_id,
      rank = excluded.rank,
      added_at = excluded.added_at,
      updated_at = excluded.updated_at`,
    [db.user, item.id, item.sectionId, item.pageBlockId, item.rank, item.addedAt, item.updatedAt],
  );
}

function deleteMissingSidebarItems(db: UserDb, sectionId: string, itemIds: Set<string>): void {
  const existing = rows(db, "SELECT id FROM sidebar_items WHERE user_id = ? AND section_id = ?", [db.user, sectionId]).map((row) =>
    String(row.id),
  );

  for (const id of existing) {
    if (!itemIds.has(id)) db.run("DELETE FROM sidebar_items WHERE user_id = ? AND id = ?", [db.user, id]);
  }
}

function loadClientInfo(db: UserDb): ClientInfo | null {
  const activeSession = firstRow(db, "SELECT workspace_user_id FROM account_sessions WHERE active = 1 LIMIT 1");
  if (!activeSession) return null;

  const activeWorkspaceUserId = String(activeSession.workspace_user_id);
  const userRow = firstRow(db, "SELECT * FROM workspace_users WHERE user_id = ? AND id = ?", [activeWorkspaceUserId, activeWorkspaceUserId]);
  if (!userRow) return null;
  const workspaceUser = deserializeUser(userRow);
  const workspaceRow = firstRow(db, "SELECT * FROM workspaces WHERE user_id = ? AND id = ?", [activeWorkspaceUserId, workspaceUser.workspaceId]);
  if (!workspaceRow) return null;

  return { activeWorkspaceUserId, workspaceUser, workspace: deserializeWorkspace(workspaceRow) };
}

function loadAccounts(db: SqlDatabase): Array<StoredWorkspaceUser & { token: string; workspace: StoredWorkspace; active: boolean }> {
  return rows(
    db,
    `SELECT s.token, s.active, u.*, w.id AS w_id
     FROM account_sessions s
     JOIN workspace_users u ON u.user_id = s.workspace_user_id AND u.id = s.workspace_user_id
     JOIN workspaces w ON w.user_id = u.user_id AND w.id = u.workspace_id
     ORDER BY s.active DESC, s.updated_at DESC`,
  ).flatMap((row) => {
    const user = deserializeUser(row);
    const workspaceRow = firstRow(db, "SELECT * FROM workspaces WHERE user_id = ? AND id = ?", [String(row.id), String(row.w_id)]);
    if (!workspaceRow) return [];
    return [{ ...user, token: String(row.token), workspace: deserializeWorkspace(workspaceRow), active: Number(row.active) === 1 }];
  });
}

function upsertUser(db: UserDb, user: StoredWorkspaceUser): void {
  db.run(
    `INSERT INTO workspace_users (user_id, id, workspace_id, name, email, account_type, status, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(user_id, id) DO UPDATE SET
       workspace_id = excluded.workspace_id,
       name = excluded.name,
       email = excluded.email,
       account_type = excluded.account_type,
       status = excluded.status,
       updated_at = excluded.updated_at`,
    [db.user, user.id, user.workspaceId, user.name, user.email, user.accountType, user.status, new Date().toISOString()],
  );
}

function upsertActor(
  db: UserDb,
  workspaceId: string,
  actor: { id: string; name: string; email: string },
): void {
  db.run(
    `INSERT INTO actors (user_id, id, workspace_id, name, email)
     VALUES (?, ?, ?, ?, ?)
     ON CONFLICT(user_id, id, workspace_id) DO UPDATE SET
       name = excluded.name,
       email = excluded.email`,
    [db.user, actor.id, workspaceId, actor.name, actor.email],
  );
}

function upsertWorkspace(db: UserDb, workspace: StoredWorkspace): void {
  db.run(
    `INSERT INTO workspaces (user_id, id, name, slug)
     VALUES (?, ?, ?, ?)
     ON CONFLICT(user_id, id) DO UPDATE SET
       name = excluded.name,
       slug = excluded.slug`,
    [db.user, workspace.id, workspace.name, workspace.slug],
  );
}

function loadSnapshot(db: UserDb): LocalSnapshot | null {
  const rootIdRow = firstRow(db, "SELECT value FROM meta WHERE user_id = ? AND key = ?", [db.user, "root_block_id"]);
  if (!rootIdRow) return null;

  const rootRow = firstRow(db, "SELECT * FROM blocks WHERE user_id = ? AND id = ?", [db.user, String(rootIdRow.value)]);
  if (!rootRow) return null;

  const root = deserializeBlock(rootRow);
  const workspaceRow = firstRow(db, "SELECT id, name, slug FROM workspaces WHERE user_id = ? AND id = ?", [db.user, root.workspaceId]);
  const actorRow = firstRow(db, "SELECT id, name, email FROM actors WHERE user_id = ? AND id = ? AND workspace_id = ?", [db.user, db.user, root.workspaceId]);
  if (!workspaceRow || !actorRow) return null;

  return {
    workspace: {
      id: String(workspaceRow.id),
      name: String(workspaceRow.name),
      slug: String(workspaceRow.slug),
    },
    actor: {
      id: String(actorRow.id),
      name: String(actorRow.name),
      email: String(actorRow.email),
    },
    root,
    blocks: pageDescendants(db, root).filter((block) => block.alive),
  };
}

function loadPage(db: UserDb, pageBlockId: string): LocalSnapshot | null {
  const page = firstRow(db, "SELECT * FROM blocks WHERE user_id = ? AND id = ?", [db.user, pageBlockId]);
  if (!page) return loadSnapshot(db);

  const workspaceRow = firstRow(db, "SELECT id, name, slug FROM workspaces WHERE user_id = ? AND id = ?", [
    db.user,
    String(page.workspace_id),
  ]);
  const actorRow = firstRow(db, "SELECT id, name, email FROM actors WHERE user_id = ? AND id = ? AND workspace_id = ?", [
    db.user,
    db.user,
    String(page.workspace_id),
  ]);

  if (!workspaceRow || !actorRow) return null;

  const root = deserializeBlock(page);
  const blocks = pageDescendants(db, root).filter((block) => block.alive);
  // A table's rows load with the table, not with the page.
  const contentMissing = root.type !== "table" && pageContentMissing(db, root);

  return {
    workspace: {
      id: String(workspaceRow.id),
      name: String(workspaceRow.name),
      slug: String(workspaceRow.slug),
    },
    actor: {
      id: String(actorRow.id),
      name: String(actorRow.name),
      email: String(actorRow.email),
    },
    root,
    blocks,
    ...(contentMissing ? { contentMissing } : {}),
  };
}

/**
 * Whether the page is known only from the workspace's structure: its content was never loaded
 * (`page:load`) and blocks it lists aren't stored. Child pages are shown as links, so their content
 * doesn't count.
 */
function pageContentMissing(db: UserDb, root: StoredBlock): boolean {
  const loaded = firstRow(db, "SELECT 1 FROM page_versions WHERE user_id = ? AND page_id = ? AND content_version IS NOT NULL", [db.user, root.id]);
  if (loaded) return false;
  return rows(
    db,
    `WITH RECURSIVE subtree(id) AS (
       SELECT value FROM json_each(?)
       UNION
       SELECT child.value FROM subtree
       JOIN blocks b ON b.user_id = ? AND b.id = subtree.id AND b.type NOT IN ('page', 'database', 'conversation', 'agent', 'app')
       JOIN json_each(b.children_json) child
     )
     SELECT 1 FROM subtree LEFT JOIN blocks b ON b.user_id = ? AND b.id = subtree.id WHERE b.id IS NULL LIMIT 1`,
    [serializeJson(root.children), db.user, db.user],
  ).length > 0;
}

/** The blocks below `root` along the children lists (a branch page lists blocks living elsewhere). */
function pageDescendants(db: UserDb, root: StoredBlock): StoredBlock[] {
  return rows(
    db,
    `WITH RECURSIVE subtree(id) AS (
       SELECT value FROM json_each(?)
       UNION
       SELECT child.value FROM subtree
       JOIN blocks b ON b.user_id = ? AND b.id = subtree.id
       JOIN json_each(b.children_json) child
     )
     SELECT b.* FROM subtree JOIN blocks b ON b.user_id = ? AND b.id = subtree.id AND b.workspace_id = ?`,
    [serializeJson(root.children), db.user, db.user, root.workspaceId],
  ).map(deserializeBlock);
}

function loadPageRecord(db: UserDb, pageBlockId: string): LocalPageRecord | null {
  const row = firstRow(db, "SELECT * FROM local_pages WHERE user_id = ? AND page_block_id = ?", [db.user, pageBlockId]);
  if (!row) return null;

  return {
    pageBlockId: String(row.page_block_id),
    workspaceId: String(row.workspace_id),
    offlineEnabled: Number(row.offline_enabled) === 1,
    lastOpenedAt: String(row.last_opened_at),
    lastSyncedAt: row.last_synced_at === null ? null : String(row.last_synced_at),
    syncCursorTime: row.sync_cursor_time === null ? null : String(row.sync_cursor_time),
  };
}

function deserializeBlock(row: Record<string, SqlValue>): StoredBlock {
  return {
    id: String(row.id),
    workspaceId: String(row.workspace_id),
    spaceId: String(row.space_id),
    permissionMode: (row.permission_mode ?? "inherit") as StoredBlock["permissionMode"],
    type: String(row.type) as StoredBlock["type"],
    alive: Number(row.alive) === 1,
    parentId: row.parent_id === null ? null : String(row.parent_id),
    children: parseJson(String(row.children_json)),
    properties: parseJson(String(row.properties_json)),
    text: String(row.text),
    textSpans: parseJson(String(row.text_spans_json)),
    updatedAt: row.updated_at === null ? undefined : String(row.updated_at),
    updatedBy: row.updated_by === null || row.updated_by === undefined ? null : String(row.updated_by),
  };
}

function deserializeUser(row: Record<string, SqlValue>): StoredWorkspaceUser {
  return {
    id: String(row.id),
    workspaceId: String(row.workspace_id),
    name: String(row.name),
    email: String(row.email),
    accountType: String(row.account_type) as StoredWorkspaceUser["accountType"],
    status: String(row.status) as StoredWorkspaceUser["status"],
  };
}

function deserializeWorkspace(row: Record<string, SqlValue>): StoredWorkspace {
  return {
    id: String(row.id),
    name: String(row.name),
    slug: String(row.slug),
  };
}

function deserializeSidebarSection(row: Record<string, SqlValue>): SidebarSection {
  return {
    id: String(row.id),
    workspaceId: String(row.workspace_id),
    userId: String(row.user_id),
    kind: String(row.kind) as SidebarSection["kind"],
    spaceId: row.space_id === null || row.space_id === undefined ? undefined : String(row.space_id),
    canCreate: Number(row.can_create) === 1,
    title: String(row.title),
    rank: String(row.rank),
    collapsed: Number(row.collapsed) === 1,
    updatedAt: String(row.updated_at),
    items: [],
  };
}

function deserializeSidebarItem(row: Record<string, SqlValue>): SidebarSection["items"][number] {
  return {
    id: String(row.id),
    sectionId: String(row.section_id),
    pageBlockId: String(row.page_block_id),
    rank: String(row.rank),
    addedAt: String(row.added_at),
    updatedAt: String(row.updated_at),
  };
}

function deserializeOutbox(row: Record<string, SqlValue>): OutboxTransaction {
  return {
    id: String(row.id),
    workspaceId: String(row.workspace_id),
    actorId: String(row.actor_id),
    deviceId: String(row.device_id),
    clientTransactionId: String(row.client_transaction_id),
    clientCreatedAt: String(row.client_created_at),
    operations: parseJson(String(row.operations_json)),
    status: String(row.status) as OutboxTransaction["status"],
    attemptCount: Number(row.attempt_count),
    lastError: row.last_error === null ? null : String(row.last_error),
    labels: row.labels_json === null ? null : parseJson<ChangeLabels>(String(row.labels_json)),
  };
}

function deserializeCall(row: Record<string, SqlValue>): UnsentCall {
  return {
    requestId: String(row.request_id),
    workspaceId: String(row.workspace_id),
    appId: String(row.app_id),
    embedBlockId: row.embed_block_id === null ? null : String(row.embed_block_id),
    kind: String(row.kind) as UnsentCall["kind"],
    name: String(row.name),
    args: parseJson(String(row.args_json)),
    status: String(row.status) as UnsentCall["status"],
    lastError: row.last_error === null ? null : String(row.last_error),
    createdAt: String(row.created_at),
  };
}

function structureRows(db: UserDb, workspaceId: string, condition: string, params: SqlValue[]): Array<Record<string, SqlValue>> {
  return rows(
    db,
    `SELECT b.* FROM blocks b
     LEFT JOIN blocks parent ON parent.user_id = b.user_id AND parent.id = b.parent_id
     WHERE b.user_id = ? AND b.workspace_id = ? AND b.alive = 1
       AND b.type IN ('page', 'database', 'table', 'conversation', 'agent', 'app')
       AND NOT (b.type = 'page' AND COALESCE(parent.type, '') = 'table') ${condition}`,
    [db.user, workspaceId, ...params],
  );
}

// Below SQLite's limit on parameters.
function chunks<T>(values: T[], size = 500): T[][] {
  return Array.from({ length: Math.ceil(values.length / size) }, (_, index) => values.slice(index * size, (index + 1) * size));
}

function firstRow(db: SqlDatabase, sql: string, params: SqlValue[] = []): Record<string, SqlValue> | null {
  return rows(db, sql, params)[0] ?? null;
}

function rows(db: SqlDatabase, sql: string, params: SqlValue[] = []): Array<Record<string, SqlValue>> {
  const result = db.exec(sql, params)[0];
  if (!result) return [];

  return result.values.map((values) =>
    Object.fromEntries(result.columns.map((column, index) => [column, values[index]])),
  );
}
