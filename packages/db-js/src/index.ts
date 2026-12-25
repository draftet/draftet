import { Schema } from "effect";
import { BlockType, TextSpan, type Operation, type TableCellValue, type TableFieldType, type UUID, type Wire } from "protocol-js";

export * from "./offline.js";

export const StoredBlock = Schema.Struct({
  id: Schema.String,
  workspaceId: Schema.String,
  spaceId: Schema.String,
  permissionMode: Schema.optional(Schema.Literals(["inherit", "restricted"])),
  type: BlockType,
  alive: Schema.Boolean,
  parentId: Schema.NullOr(Schema.String),
  children: Schema.Array(Schema.String),
  properties: Schema.Record(Schema.String, Schema.Unknown),
  text: Schema.String,
  textSpans: Schema.Array(TextSpan),
  updatedAt: Schema.optional(Schema.String),
  updatedBy: Schema.optional(Schema.NullOr(Schema.String)),
});
export type StoredBlock = Wire<typeof StoredBlock>;

export const StoredWorkspace = Schema.Struct({
  id: Schema.String,
  name: Schema.String,
  slug: Schema.String,
});
export type StoredWorkspace = Wire<typeof StoredWorkspace>;

export const StoredActor = Schema.Struct({
  id: Schema.String,
  name: Schema.String,
  email: Schema.String,
});
export type StoredActor = Wire<typeof StoredActor>;

export const StoredWorkspaceUser = Schema.Struct({
  ...StoredActor.fields,
  workspaceId: Schema.String,
  accountType: Schema.Literals(["owner", "member", "guest"]),
  status: Schema.Literals(["invited", "active", "suspended", "removed"]),
});
export type StoredWorkspaceUser = Wire<typeof StoredWorkspaceUser>;

export type StoredAccountSession = {
  workspaceUserId: UUID;
  token: string;
  active: boolean;
  updatedAt: string;
};

export type ClientInfo = {
  activeWorkspaceUserId: UUID;
  workspaceUser: StoredWorkspaceUser;
  workspace: StoredWorkspace;
};

export const AccessSnapshot = Schema.Struct({
  capabilitySchema: Schema.Number,
  workspace: Schema.String,
  spaces: Schema.Record(Schema.String, Schema.String),
  resources: Schema.Record(Schema.String, Schema.String),
});
export type AccessSnapshot = Wire<typeof AccessSnapshot>;

export const SidebarSectionKind = Schema.Literals(["private", "favorites", "space", "shared", "recent"]);
export type SidebarSectionKind = typeof SidebarSectionKind.Type;

export const SidebarItem = Schema.Struct({
  id: Schema.String,
  sectionId: Schema.String,
  pageBlockId: Schema.String,
  rank: Schema.String,
  addedAt: Schema.String,
  updatedAt: Schema.String,
  page: Schema.optional(StoredBlock),
});
export type SidebarItem = Wire<typeof SidebarItem>;

export const SidebarSection = Schema.Struct({
  id: Schema.String,
  workspaceId: Schema.String,
  userId: Schema.String,
  kind: SidebarSectionKind,
  spaceId: Schema.optional(Schema.String),
  canCreate: Schema.optional(Schema.Boolean),
  title: Schema.String,
  rank: Schema.String,
  collapsed: Schema.Boolean,
  updatedAt: Schema.String,
  items: Schema.Array(SidebarItem),
});
export type SidebarSection = Wire<typeof SidebarSection>;

/** The sidebar's sections; the pages below their items are in the structure (`Backend.PageSync`). */
/** The order of the sidebar's sections and the hidden ones, by section key (`sidebarLayout.mjs`). */
export const SidebarLayout = Schema.Struct({ order: Schema.Array(Schema.String), hidden: Schema.Array(Schema.String) });
export type SidebarLayout = Wire<typeof SidebarLayout>;

export const SidebarResponse = Schema.Struct({
  sections: Schema.Array(SidebarSection),
  layout: Schema.optional(SidebarLayout),
  access: Schema.optional(AccessSnapshot),
});
export type SidebarResponse = Wire<typeof SidebarResponse>;

export const LocalSnapshot = Schema.Struct({
  workspace: StoredWorkspace,
  actor: StoredActor,
  root: StoredBlock,
  blocks: Schema.Array(StoredBlock),
  /** Blocks of the page aren't on this device: its content was never loaded here. */
  contentMissing: Schema.optional(Schema.Boolean),
  eventCursor: Schema.optional(Schema.Number),
  access: Schema.optional(AccessSnapshot),
});
export type LocalSnapshot = Wire<typeof LocalSnapshot>;

export type LocalPageStore = {
  saveSnapshot(snapshot: LocalSnapshot): Promise<void>;
  loadSnapshot(): Promise<LocalSnapshot | null>;
};

export type LocalPageRecord = {
  pageBlockId: UUID;
  workspaceId: UUID;
  offlineEnabled: boolean;
  lastOpenedAt: string;
  lastSyncedAt: string | null;
  syncCursorTime: string | null;
};

export const PageSyncResponse = Schema.Struct({
  workspace: StoredWorkspace,
  actor: StoredActor,
  pageId: Schema.String,
  syncedAt: Schema.String,
  /** `textState` is the block's base64 Loro snapshot, present when the block has text. */
  blocks: Schema.Array(Schema.Struct({ ...StoredBlock.fields, textState: Schema.optional(Schema.String) })),
  access: Schema.optional(AccessSnapshot),
});
export type PageSyncResponse = Wire<typeof PageSyncResponse>;

export type OutboxTransaction = {
  id: UUID;
  workspaceId: UUID;
  actorId: UUID;
  deviceId: string;
  clientTransactionId: UUID;
  clientCreatedAt: string;
  operations: unknown[];
  /**
   * `held`: a page edit made offline, sent later as part of its page's offline merge.
   * `rejected`: refused by the server and dropped. `kept`: refused, but it writes content: kept
   * here and sent again when the device reconnects.
   */
  status: "pending" | "pushing" | "accepted" | "failed" | "held" | "rejected" | "kept";
  attemptCount: number;
  lastError: string | null;
  /** What the operations' ids are called, to show them once the server no longer knows them. */
  labels?: ChangeLabels | null;
};

/** Names of what a table change is about, as they were when it was made. */
export type ChangeLabels = {
  table?: string;
  rows?: Record<UUID, string>;
  fields?: Record<UUID, { name: string; type: string; options?: Record<UUID, string> }>;
};

/** A call of an app's mutation or action with what the person entered (`client/AppCalls.ts`). */
export type UnsentCall = {
  requestId: UUID;
  workspaceId: UUID;
  appId: UUID;
  embedBlockId: string | null;
  kind: "mutation" | "action";
  name: string;
  args: unknown;
  /**
   * `sending`: no answer yet. `queued`: sent when the device reconnects, as its app allows.
   * `failed`: not sent or refused; only the person sends it again.
   */
  status: "sending" | "queued" | "failed";
  lastError: string | null;
  createdAt: string;
};

/** What was typed into a cell that isn't saved yet. */
export type CellDraft = {
  workspaceId: UUID;
  tableId: UUID;
  rowId: UUID;
  fieldId: UUID;
  value: string;
  base: string | null;
  labels: ChangeLabels | null;
  /** The tab it's typed in: once that's gone, the draft was left behind. */
  tabId: string;
  updatedAt: string;
};

export type NewOutboxTransaction = Omit<OutboxTransaction, "status" | "attemptCount" | "lastError">;

export function applyOperationsToBlocks(
  blocks: StoredBlock[],
  workspaceId: UUID,
  changedAt: string,
  operations: Operation[],
  changedBy?: UUID | null,
): StoredBlock[] {
  const byId = new Map(blocks.map((block) => [block.id, block]));

  for (const operation of operations) {
    applyOperation(byId, workspaceId, changedAt, changedBy, operation);
  }

  return Array.from(byId.values());
}

export function createPendingOutboxTransaction(transaction: NewOutboxTransaction): OutboxTransaction {
  return {
    ...transaction,
    status: "pending",
    attemptCount: 0,
    lastError: null,
  };
}

export function markOutboxAccepted(transaction: OutboxTransaction): OutboxTransaction {
  return {
    ...transaction,
    status: "accepted",
    lastError: null,
  };
}

export function markOutboxFailed(transaction: OutboxTransaction, error: string): OutboxTransaction {
  if (transaction.status === "accepted") return transaction;

  return {
    ...transaction,
    status: "failed",
    attemptCount: transaction.attemptCount + 1,
    lastError: error,
  };
}

/**
 * The local view after a sync: the synced blocks with the transactions the server hasn't accepted
 * yet applied again on top. A sync answered before they were sent would otherwise undo them, e.g.
 * drop a block just created from its parent's children.
 */
export function rebasePendingTransactions(blocks: StoredBlock[], transactions: OutboxTransaction[]): StoredBlock[] {
  return pendingOutboxTransactions(transactions).reduce(
    (current, transaction) =>
      applyOperationsToBlocks(current, transaction.workspaceId, transaction.clientCreatedAt, transaction.operations as Operation[], transaction.actorId),
    blocks,
  );
}

export function mergeChangedBlocks(localBlocks: StoredBlock[], changedBlocks: StoredBlock[]): StoredBlock[] {
  const byId = new Map(localBlocks.map((block) => [block.id, block]));

  for (const changed of changedBlocks) {
    const existing = byId.get(changed.id);
    if (!existing || compareUpdatedAt(changed.updatedAt, existing.updatedAt) >= 0) {
      byId.set(changed.id, changed);
    }
  }

  return Array.from(byId.values());
}

export function visiblePageBlocks(blocks: StoredBlock[], rootBlockId: UUID): StoredBlock[] {
  const byId = new Map(blocks.map((block) => [block.id, block]));
  const result: StoredBlock[] = [];
  const queue = [...(byId.get(rootBlockId)?.children ?? [])];
  const seen = new Set<UUID>();

  while (queue.length > 0) {
    const id = queue.shift()!;
    if (seen.has(id)) continue;
    seen.add(id);

    const block = byId.get(id);
    if (!block || !block.alive) continue;

    result.push(block);
    queue.push(...block.children);
  }

  return result;
}

export function pageTreeBlockIds(blocks: StoredBlock[], rootBlockId: UUID): Set<UUID> {
  const byParent = new Map<UUID, StoredBlock[]>();
  for (const block of blocks) {
    if (!block.parentId) continue;
    byParent.set(block.parentId, [...(byParent.get(block.parentId) ?? []), block]);
  }

  const result = new Set<UUID>();
  const queue = [rootBlockId];

  while (queue.length > 0) {
    const id = queue.shift()!;
    if (result.has(id)) continue;

    result.add(id);
    queue.push(...(byParent.get(id) ?? []).map((block) => block.id));
  }

  return result;
}

export function retainedBlockIdsForPages(blocks: StoredBlock[], pageBlockIds: UUID[]): Set<UUID> {
  const result = new Set<UUID>();

  for (const pageBlockId of pageBlockIds) {
    for (const blockId of pageTreeBlockIds(blocks, pageBlockId)) {
      result.add(blockId);
    }
  }

  return result;
}

export function cleanupUnretainedBlocks(blocks: StoredBlock[], retainedPageBlockIds: UUID[]): StoredBlock[] {
  const retained = retainedBlockIdsForPages(blocks, retainedPageBlockIds);
  return blocks.filter((block) => retained.has(block.id));
}

export function pendingOutboxTransactions(transactions: OutboxTransaction[]): OutboxTransaction[] {
  return transactions
    .filter((transaction) => transaction.status === "pending" || transaction.status === "failed" || transaction.status === "held")
    .sort((a, b) => {
      const timeCompare = a.clientCreatedAt.localeCompare(b.clientCreatedAt);
      if (timeCompare !== 0) return timeCompare;
      return a.clientTransactionId.localeCompare(b.clientTransactionId);
    });
}

/** Whether a flush for this workspace and user sends the transaction; flushes send them in order. */
export function shouldFlushOutboxTransaction(transaction: OutboxTransaction, workspaceId: string, actorId: string): boolean {
  return transaction.workspaceId === workspaceId && transaction.actorId === actorId;
}

function compareUpdatedAt(a: string | undefined, b: string | undefined): number {
  if (a === b) return 0;
  if (!a) return -1;
  if (!b) return 1;
  return a.localeCompare(b);
}

function removeFromOtherParents(
  byId: Map<UUID, StoredBlock>,
  childId: UUID,
  parentId: UUID,
  changedAt: string,
  changedBy: UUID | null | undefined,
): void {
  for (const parent of byId.values()) {
    if (parent.id === parentId || !parent.children.includes(childId)) continue;

    byId.set(parent.id, {
      ...parent,
      children: removeId(parent.children, childId),
      updatedAt: changedAt,
      updatedBy: changedBy ?? parent.updatedBy,
    });
  }
}

function addToParentChildren(
  byId: Map<UUID, StoredBlock>,
  parentId: UUID | null,
  childId: UUID,
  changedAt: string,
  changedBy: UUID | null | undefined,
): void {
  if (!parentId) return;

  const parent = byId.get(parentId);
  if (!parent || parent.children.includes(childId)) return;

  byId.set(parent.id, {
    ...parent,
    children: [...parent.children, childId],
    updatedAt: changedAt,
    updatedBy: changedBy ?? parent.updatedBy,
  });
}

function setChildParent(
  byId: Map<UUID, StoredBlock>,
  childId: UUID,
  parentId: UUID,
  changedAt: string,
  changedBy: UUID | null | undefined,
): void {
  const child = byId.get(childId);
  if (!child || child.parentId === parentId) return;

  byId.set(child.id, {
    ...child,
    parentId,
    updatedAt: changedAt,
    updatedBy: changedBy ?? child.updatedBy,
  });
}

function clearChildParent(
  byId: Map<UUID, StoredBlock>,
  childId: UUID,
  parentId: UUID,
  changedAt: string,
  changedBy: UUID | null | undefined,
): void {
  const child = byId.get(childId);
  if (!child || child.parentId !== parentId) return;

  byId.set(child.id, {
    ...child,
    parentId: null,
    updatedAt: changedAt,
    updatedBy: changedBy ?? child.updatedBy,
  });
}

function applyOperation(
  byId: Map<UUID, StoredBlock>,
  workspaceId: UUID,
  changedAt: string,
  changedBy: UUID | null | undefined,
  operation: Operation,
): void {
  switch (operation.command) {
    case "set": {
      // Text arrives separately (`textResults`); a set applied again (rebase) keeps it.
      const existing = byId.get(operation.args.id);
      byId.set(operation.args.id, normalizeBlockShape({
        id: operation.args.id,
        workspaceId,
        spaceId: operation.args.space_id ?? byId.get(operation.args.parent_id ?? "")?.spaceId ?? "",
        type: operation.args.type,
        alive: operation.args.alive ?? true,
        parentId: operation.args.parent_id ?? null,
        children: operation.args.children ?? [],
        properties: operation.args.properties ?? defaultProperties(operation.args.type),
        text: existing?.text ?? "",
        textSpans: existing?.textSpans ?? [],
        updatedAt: changedAt,
        updatedBy: changedBy ?? null,
      }));
      return;
    }

    case "update": {
      const block = byId.get(operation.pointer.id);
      if (!block) return;

      const nextType = operation.args.type ?? block.type;
      byId.set(block.id, normalizeBlockShape({
        ...block,
        type: nextType,
        alive: operation.args.alive ?? block.alive,
        parentId: operation.args.parent_id === undefined ? block.parentId : operation.args.parent_id,
        children: operation.args.children ?? block.children,
        properties: operation.args.properties ?? (operation.args.type ? defaultProperties(nextType) : block.properties),
        updatedAt: changedAt,
        updatedBy: changedBy ?? block.updatedBy,
      }));
      return;
    }

    case "setParent": {
      const block = byId.get(operation.pointer.id);
      if (!block) return;
      const parent = byId.get(operation.args.parentId);
      const inheritedSpace = !parent ? {} : { spaceId: parent.spaceId };

      removeFromOtherParents(byId, block.id, operation.args.parentId, changedAt, changedBy);
      addToParentChildren(byId, operation.args.parentId, block.id, changedAt, changedBy);
      byId.set(block.id, {
        ...block,
        ...inheritedSpace,
        parentId: operation.args.parentId,
        updatedAt: changedAt,
        updatedBy: changedBy ?? block.updatedBy,
      });
      return;
    }

    case "listAfter": {
      const parent = byId.get(operation.pointer.id);
      if (!parent) return;

      removeFromOtherParents(byId, operation.args.id, parent.id, changedAt, changedBy);
      setChildParent(byId, operation.args.id, parent.id, changedAt, changedBy);
      byId.set(parent.id, {
        ...parent,
        children: insertAfter(removeId(parent.children, operation.args.id), operation.args.id, operation.args.afterId),
        updatedAt: changedAt,
        updatedBy: changedBy ?? parent.updatedBy,
      });
      return;
    }

    case "listBefore": {
      const parent = byId.get(operation.pointer.id);
      if (!parent) return;

      removeFromOtherParents(byId, operation.args.id, parent.id, changedAt, changedBy);
      setChildParent(byId, operation.args.id, parent.id, changedAt, changedBy);
      byId.set(parent.id, {
        ...parent,
        children: insertBefore(removeId(parent.children, operation.args.id), operation.args.id, operation.args.beforeId),
        updatedAt: changedAt,
        updatedBy: changedBy ?? parent.updatedBy,
      });
      return;
    }

    case "insertChildrenAfter": {
      const parent = byId.get(operation.pointer.id);
      if (!parent) return;

      let children = parent.children;
      for (const id of operation.args.ids) children = removeId(children, id);
      children = insertManyAfter(children, operation.args.ids, operation.args.afterId);

      for (const id of operation.args.ids) removeFromOtherParents(byId, id, parent.id, changedAt, changedBy);
      byId.set(parent.id, { ...parent, children, updatedAt: changedAt, updatedBy: changedBy ?? parent.updatedBy });

      for (const id of operation.args.ids) {
        const child = byId.get(id);
        if (!child) continue;

        byId.set(child.id, {
          ...child,
          spaceId: parent.spaceId,
          alive: true,
          parentId: parent.id,
          updatedAt: changedAt,
          updatedBy: changedBy ?? child.updatedBy,
        });
      }
      return;
    }

    case "listRemove": {
      const parent = byId.get(operation.pointer.id);
      if (!parent) return;

      clearChildParent(byId, operation.args.id, parent.id, changedAt, changedBy);
      byId.set(parent.id, {
        ...parent,
        children: removeId(parent.children, operation.args.id),
        updatedAt: changedAt,
        updatedBy: changedBy ?? parent.updatedBy,
      });
      return;
    }

    // Text is applied by the caller: it holds the Loro document and stores the rendered result.
    case "textUpdate":
    case "sidebarAddPrivatePage":
    case "sidebarAddFavorite":
    case "sidebarSetLayout":
    case "sidebarMoveItem":
    case "pageOpened":
    case "createTableField":
    case "updateTableField":
    case "createTableRow":
    case "deleteTableRow":
    case "setTableCell":
    case "addTableRelation":
    case "removeTableRelation":
      return;
    case "setTableViewFieldVisibility": {
      const block = byId.get(operation.pointer.id);
      if (!block || block.type !== "table_view") return;
      const current = block.properties.fieldVisibility;
      const fieldVisibility = current && typeof current === "object" && !Array.isArray(current)
        ? current as Record<string, unknown>
        : {};
      byId.set(block.id, {
        ...block,
        properties: {
          ...block.properties,
          fieldVisibility: { ...fieldVisibility, [operation.args.fieldId]: operation.args.visible },
        },
        updatedAt: changedAt,
        updatedBy: changedBy ?? block.updatedBy,
      });
      return;
    }
    case "reorderTableViewField": {
      const block = byId.get(operation.pointer.id);
      if (!block || block.type !== "table_view") return;
      const current = Array.isArray(block.properties.fieldOrder)
        ? block.properties.fieldOrder.filter((id): id is string => typeof id === "string")
        : [];
      const withoutField = removeId(current, operation.args.fieldId);
      const fieldOrder = operation.args.beforeFieldId
        ? insertBefore(withoutField, operation.args.fieldId, operation.args.beforeFieldId)
        : [...withoutField, operation.args.fieldId];
      byId.set(block.id, {
        ...block,
        properties: { ...block.properties, fieldOrder },
        updatedAt: changedAt,
        updatedBy: changedBy ?? block.updatedBy,
      });
      return;
    }
  }
}

function normalizeBlockShape(block: StoredBlock): StoredBlock {
  return { ...block, properties: normalizeProperties(block.type, block.properties) };
}

function normalizeProperties(type: BlockType, properties: Record<string, unknown>): Record<string, unknown> {
  const defaults = defaultProperties(type);
  return Object.fromEntries(Object.keys(defaults).map((key) => [key, properties[key] ?? defaults[key]]));
}

function defaultProperties(type: BlockType): Record<string, unknown> {
  switch (type) {
    case "todo":
      return { checked: false };
    case "code":
      return { language: "plaintext" };
    case "callout":
      return { icon: "info", color: "gray" };
    case "page":
      return { icon: null, cover: null, fullWidth: false };
    case "table_view":
      return {
        tableBlockId: null,
        viewType: "grid",
        fieldOrder: [],
        fieldVisibility: {},
        filter: {},
        defaultFilter: {},
        sort: [],
        sortLocked: false,
        html: "",
        groupByFieldId: null,
        hideEmptyGroups: false,
        groupOrder: [],
        dateFieldId: null,
        endDateFieldId: null,
        calendarRange: "month",
        timelineScale: "month",
        timelineShowTable: true,
        cardSize: "medium",
      };
    case "database_view":
      return { viewId: null };
    case "html":
      return { html: "" };
    case "embed":
      return { url: "", height: null, width: null, caption: "" };
    case "app":
      return { ui: {}, functions: "", tables: [] };
    case "app_embed":
      return { appId: null, entry: "main", props: {} };
    case "image":
      return { fileAssetId: null, caption: "", altText: "", width: null };
    case "file":
      return { fileAssetId: null, caption: "" };
    case "table":
    case "conversation":
    case "agent":
    case "text":
    case "heading_1":
    case "heading_2":
    case "heading_3":
    case "heading_4":
    case "bullet_list":
    case "numbered_list":
    case "quote":
    case "divider":
      return {};
  }
}

function removeId(children: UUID[], id: UUID): UUID[] {
  return children.filter((item) => item !== id);
}

function insertAfter(children: UUID[], id: UUID, afterId?: UUID): UUID[] {
  if (!afterId) return [...children, id];

  const index = children.indexOf(afterId);
  if (index === -1) return [...children, id];

  return [...children.slice(0, index + 1), id, ...children.slice(index + 1)];
}

function insertBefore(children: UUID[], id: UUID, beforeId?: UUID): UUID[] {
  if (!beforeId) return [id, ...children];

  const index = children.indexOf(beforeId);
  if (index === -1) return [id, ...children];

  return [...children.slice(0, index), id, ...children.slice(index)];
}

function insertManyAfter(children: UUID[], ids: UUID[], afterId?: UUID): UUID[] {
  if (!afterId) return [...children, ...ids];

  const index = children.indexOf(afterId);
  if (index === -1) return [...children, ...ids];

  return [...children.slice(0, index + 1), ...ids, ...children.slice(index + 1)];
}

/**
 * Bumped when the local schema changes: what the server can send again is dropped and filled
 * again, the \`sqliteDurableTables\` stay (\`localStore.ts\`).
 */
export const sqliteSchemaVersion = 4;

/**
 * What only this device has (and the blocks its unsent page edits are about): never dropped. A
 * change to one of these must work on the rows there: add columns to \`sqliteAddedColumns\`.
 */
export const sqliteDurableTables = [
  "outbox_transactions",
  "kept_merges",
  "local_bases",
  "blocks",
  "unsent_calls",
  "cell_drafts",
  "account_sessions",
  "workspace_users",
  "workspaces",
];

/** Columns durable tables got after they were first created: \`[table, column, definition]\`. */
export const sqliteAddedColumns: Array<[table: string, column: string, definition: string]> = [
  ["outbox_transactions", "labels_json", "TEXT"],
];

/**
 * The device's local database. Every account signed in on the device has its own rows: each
 * table has the user they belong to (\`user_id\`; the outbox's \`actor_id\`, the sessions'
 * \`workspace_user_id\`), and every key starts with it.
 */
export const sqliteSchema = `
CREATE TABLE IF NOT EXISTS meta (
  user_id TEXT NOT NULL,
  key TEXT NOT NULL,
  value TEXT NOT NULL,
  PRIMARY KEY (user_id, key)
);

CREATE TABLE IF NOT EXISTS workspaces (
  user_id TEXT NOT NULL,
  id TEXT NOT NULL,
  name TEXT NOT NULL,
  slug TEXT NOT NULL,
  PRIMARY KEY (user_id, id)
);

CREATE TABLE IF NOT EXISTS workspace_users (
  user_id TEXT NOT NULL,
  id TEXT NOT NULL,
  workspace_id TEXT NOT NULL,
  name TEXT NOT NULL,
  email TEXT NOT NULL,
  account_type TEXT NOT NULL,
  status TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (user_id, id)
);

-- The accounts signed in on this device, by user.
CREATE TABLE IF NOT EXISTS account_sessions (
  workspace_user_id TEXT PRIMARY KEY,
  token TEXT NOT NULL,
  active INTEGER NOT NULL,
  updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS sidebar_sections (
  user_id TEXT NOT NULL,
  id TEXT NOT NULL,
  workspace_id TEXT NOT NULL,
  kind TEXT NOT NULL,
  space_id TEXT,
  can_create INTEGER NOT NULL DEFAULT 0,
  title TEXT NOT NULL,
  rank TEXT NOT NULL,
  collapsed INTEGER NOT NULL DEFAULT 0,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (user_id, id)
);

CREATE UNIQUE INDEX IF NOT EXISTS sidebar_sections_private_idx
  ON sidebar_sections (user_id, workspace_id, kind) WHERE kind = 'private';

CREATE TABLE IF NOT EXISTS sidebar_items (
  user_id TEXT NOT NULL,
  id TEXT NOT NULL,
  section_id TEXT NOT NULL,
  page_block_id TEXT NOT NULL,
  rank TEXT NOT NULL,
  added_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (user_id, id)
);

CREATE UNIQUE INDEX IF NOT EXISTS sidebar_items_section_page_idx
  ON sidebar_items (user_id, section_id, page_block_id);

CREATE INDEX IF NOT EXISTS sidebar_items_section_rank_idx
  ON sidebar_items (user_id, section_id, rank);

CREATE TABLE IF NOT EXISTS actors (
  user_id TEXT NOT NULL,
  id TEXT NOT NULL,
  workspace_id TEXT NOT NULL,
  name TEXT NOT NULL,
  email TEXT NOT NULL,
  PRIMARY KEY (user_id, id, workspace_id)
);

CREATE TABLE IF NOT EXISTS blocks (
  user_id TEXT NOT NULL,
  id TEXT NOT NULL,
  workspace_id TEXT NOT NULL,
  space_id TEXT NOT NULL,
  permission_mode TEXT NOT NULL DEFAULT 'inherit',
  type TEXT NOT NULL,
  alive INTEGER NOT NULL,
  parent_id TEXT,
  children_json TEXT NOT NULL,
  properties_json TEXT NOT NULL,
  text_state BLOB,
  text TEXT NOT NULL,
  text_spans_json TEXT NOT NULL,
  updated_by TEXT,
  updated_at TEXT,
  -- The user's capabilities on a page, as the structure sent them (\`Backend.PageSync\`).
  access_mask TEXT,
  PRIMARY KEY (user_id, id)
);

CREATE INDEX IF NOT EXISTS blocks_workspace_parent_idx
  ON blocks (user_id, workspace_id, parent_id);

CREATE TABLE IF NOT EXISTS local_pages (
  user_id TEXT NOT NULL,
  page_block_id TEXT NOT NULL,
  workspace_id TEXT NOT NULL,
  offline_enabled INTEGER NOT NULL DEFAULT 0,
  last_opened_at TEXT NOT NULL,
  last_synced_at TEXT,
  sync_cursor_time TEXT,
  PRIMARY KEY (user_id, page_block_id)
);

CREATE INDEX IF NOT EXISTS local_pages_last_opened_idx
  ON local_pages (user_id, last_opened_at);

-- Each page's version as the server last told (\`Backend.PageSync\`), and that of its stored content.
CREATE TABLE IF NOT EXISTS page_versions (
  user_id TEXT NOT NULL,
  page_id TEXT NOT NULL,
  workspace_id TEXT NOT NULL,
  version INTEGER NOT NULL DEFAULT 0,
  content_version INTEGER,
  PRIMARY KEY (user_id, page_id)
);

-- Each block changed here since the server last confirmed it, as it was then.
CREATE TABLE IF NOT EXISTS local_bases (
  user_id TEXT NOT NULL,
  block_id TEXT NOT NULL,
  workspace_id TEXT NOT NULL,
  content_json TEXT,
  last_transaction_id TEXT NOT NULL,
  PRIMARY KEY (user_id, block_id)
);

-- Offline merges the server refused (\`page:offline_merge\`): the device's version of a page's
-- changed blocks, sent again when the device reconnects.
CREATE TABLE IF NOT EXISTS kept_merges (
  user_id TEXT NOT NULL,
  client_merge_id TEXT NOT NULL,
  workspace_id TEXT NOT NULL,
  page_id TEXT NOT NULL,
  name TEXT NOT NULL,
  base_json TEXT NOT NULL,
  result_json TEXT NOT NULL,
  last_error TEXT,
  created_at TEXT NOT NULL,
  PRIMARY KEY (user_id, client_merge_id)
);

-- Transactions to send, by their user (\`actor_id\`).
CREATE TABLE IF NOT EXISTS outbox_transactions (
  id TEXT PRIMARY KEY,
  workspace_id TEXT NOT NULL,
  actor_id TEXT NOT NULL,
  device_id TEXT NOT NULL,
  client_transaction_id TEXT NOT NULL,
  client_created_at TEXT NOT NULL,
  operations_json TEXT NOT NULL,
  status TEXT NOT NULL,
  attempt_count INTEGER NOT NULL DEFAULT 0,
  last_error TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  labels_json TEXT
);

-- Calls of apps' functions without an answer yet, or that failed (\`UnsentCall\`).
CREATE TABLE IF NOT EXISTS unsent_calls (
  user_id TEXT NOT NULL,
  request_id TEXT NOT NULL,
  workspace_id TEXT NOT NULL,
  app_id TEXT NOT NULL,
  embed_block_id TEXT,
  kind TEXT NOT NULL,
  name TEXT NOT NULL,
  args_json TEXT NOT NULL,
  status TEXT NOT NULL,
  last_error TEXT,
  created_at TEXT NOT NULL,
  PRIMARY KEY (user_id, request_id)
);

-- What's typed into cells and not saved yet (\`CellDraft\`).
CREATE TABLE IF NOT EXISTS cell_drafts (
  user_id TEXT NOT NULL,
  row_id TEXT NOT NULL,
  field_id TEXT NOT NULL,
  tab_id TEXT NOT NULL,
  workspace_id TEXT NOT NULL,
  table_id TEXT NOT NULL,
  value TEXT NOT NULL,
  base_json TEXT NOT NULL,
  labels_json TEXT,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (user_id, row_id, field_id, tab_id)
);

-- Tables kept on this device (\`Backend.TableSync\`): loaded in parts, continuing after
-- \`load_after\` until complete, then kept current from \`cursor\` in the table change log.
CREATE TABLE IF NOT EXISTS kept_tables (
  user_id TEXT NOT NULL,
  table_id TEXT NOT NULL,
  workspace_id TEXT NOT NULL,
  cursor TEXT,
  load_after TEXT,
  complete INTEGER NOT NULL DEFAULT 0,
  -- The fields, each with its number (\`n\`), which \`cells_json\` is keyed by.
  fields_json TEXT NOT NULL DEFAULT '[]',
  -- The people rows name, by id.
  people_json TEXT NOT NULL DEFAULT '{}',
  PRIMARY KEY (user_id, table_id)
);

-- What views of a kept table need besides its fields and rows (\`Backend.TableSync\`): the
-- filters of the views the user reads the table through, by view (none for its editors), and
-- the table's task source.
CREATE TABLE IF NOT EXISTS kept_table_view_settings (
  user_id TEXT NOT NULL,
  table_id TEXT NOT NULL,
  view_filters_json TEXT NOT NULL DEFAULT '{}',
  task_source_json TEXT NOT NULL DEFAULT 'null',
  PRIMARY KEY (user_id, table_id)
);

-- The tables of a workspace the user can relate to, as last loaded.
CREATE TABLE IF NOT EXISTS table_catalogs (
  user_id TEXT NOT NULL,
  workspace_id TEXT NOT NULL,
  tables_json TEXT NOT NULL,
  PRIMARY KEY (user_id, workspace_id)
);

-- A kept table's rows: the row's own columns (title and system fields) and its other values
-- keyed by field number.
CREATE TABLE IF NOT EXISTS kept_table_rows (
  user_id TEXT NOT NULL,
  table_id TEXT NOT NULL,
  row_id TEXT NOT NULL,
  rank INTEGER,
  title TEXT,
  created_at TEXT,
  created_by TEXT,
  updated_at TEXT,
  updated_by TEXT,
  unique_number INTEGER,
  cells_json TEXT NOT NULL DEFAULT '{}',
  PRIMARY KEY (user_id, table_id, row_id)
);

-- A kept table's rows moved by hand in a view: their rank there, in place of the table's.
CREATE TABLE IF NOT EXISTS kept_view_positions (
  user_id TEXT NOT NULL,
  view_id TEXT NOT NULL,
  row_id TEXT NOT NULL,
  table_id TEXT NOT NULL,
  rank INTEGER NOT NULL,
  PRIMARY KEY (user_id, view_id, row_id)
);

CREATE INDEX IF NOT EXISTS kept_view_positions_table_row_idx ON kept_view_positions (user_id, table_id, row_id);

CREATE INDEX IF NOT EXISTS outbox_actor_status_idx ON outbox_transactions (actor_id, status);

-- Kept rows as the server last sent them, before the changes still in the outbox were applied on
-- top (\`row_json\`: the row's columns and cells, NULL for a row created here).
CREATE TABLE IF NOT EXISTS kept_table_bases (
  user_id TEXT NOT NULL,
  table_id TEXT NOT NULL,
  row_id TEXT NOT NULL,
  row_json TEXT,
  PRIMARY KEY (user_id, table_id, row_id)
);

-- Kept view positions as the server last sent them, before unsent reorders/moves were applied
-- (\`rank\`: NULL when the row had no explicit position in that view).
CREATE TABLE IF NOT EXISTS kept_view_position_bases (
  user_id TEXT NOT NULL,
  table_id TEXT NOT NULL,
  view_id TEXT NOT NULL,
  row_id TEXT NOT NULL,
  rank INTEGER,
  PRIMARY KEY (user_id, table_id, view_id, row_id)
);

CREATE UNIQUE INDEX IF NOT EXISTS outbox_client_transaction_idx
  ON outbox_transactions (workspace_id, actor_id, device_id, client_transaction_id);
`;

export function serializeJson(value: unknown): string {
  return JSON.stringify(value);
}

export function parseJson<T>(value: string): T {
  return JSON.parse(value) as T;
}
