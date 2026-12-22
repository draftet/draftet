import type { LocalSnapshot, SidebarLayout, SidebarResponse, StoredBlock } from "db-js";
import { Context, Effect, Layer } from "effect";
import { blockPointer, type BlockType, type Operation, type TextSpan } from "protocol-js";
import {
  cutLiveText,
  editPlainText,
  endAllLiveChanges,
  endLiveChange,
  insertLiveSpans,
  liveLength,
  liveSpans,
  newBlockText,
  takeLiveEdit,
  textCrdt,
  undoLiveChange,
  type LiveText,
  type TextResult,
} from "../blockText";
import { recordUndo, takeUndoEntry, type UndoEntry, type UndoFocus } from "../pageUndo";
import { Access } from "./Access";
import { AppState } from "./AppState";
import { errorMessage, Refused, TextError, type ClientError, type LocalDbError } from "./errors";
import { LocalDb } from "./LocalDb";
import { ShownPages } from "./ShownPages";
import { Sync, type TransactionOptions } from "./Sync";

export type SpaceTarget = { spaceId: string; personal: boolean; name: string };

export type CreateBlockResult = { blockId: string; snapshot: LocalSnapshot | null };

/**
 * - `split`: inserts `paragraphs[0]` at `offset` and moves what follows into new blocks after this
 *   one, one per remaining paragraph; the last also gets the moved text. Enter is `[[], []]`.
 * - `insertBefore`: an empty block before this one (Enter at the start of a non-empty block).
 * - `join`: appends the block's text to `into` and deletes the block (Backspace at its start).
 */
export type BlockTextCommand =
  | { kind: "split"; block: StoredBlock; offset: number; paragraphs: TextSpan[][] }
  | { kind: "insertBefore"; block: StoredBlock }
  | { kind: "join"; block: StoredBlock; into: StoredBlock }
  | { kind: "undo" }
  | { kind: "redo" };

type Edit = Effect.Effect<LocalSnapshot | null, ClientError>;
type Created = Effect.Effect<{ pageId: string; snapshot: LocalSnapshot | null }, ClientError>;

/** List-like blocks continue as the same type on Enter; everything else continues as text. */
const CONTINUING_TYPES: BlockType[] = ["bullet_list", "numbered_list", "todo"];

/** Pages and their blocks: reading them as this device has them, and editing them (`Sync.submitLocalTransaction`). */
export class Pages extends Context.Service<Pages, {
  recentPages(limit?: number): Effect.Effect<StoredBlock[], LocalDbError>;
  /** The sidebar's sections as this device has them. */
  sections(workspaceId: string, userId: string): Effect.Effect<SidebarResponse, LocalDbError>;
  /**
   * Structure pages as this device has them, all or `ids` of them; the user's capabilities on
   * them go into the access store.
   */
  structure(workspaceId: string, actorId: string, ids?: string[]): Effect.Effect<StoredBlock[], LocalDbError>;
  loadCachedPage(pageId: string): Effect.Effect<LocalSnapshot | null, LocalDbError>;
  createTopLevelPage(data: LocalSnapshot, target: SpaceTarget): Created;
  createTopLevelConversation(data: LocalSnapshot, target: SpaceTarget): Created;
  /** A new agent: its page, which n makes the agent with (`Backend.Agents.create_for_block!`). */
  createTopLevelAgent(data: LocalSnapshot, target: SpaceTarget): Created;
  /** An app's page (`Backend.Apps`): its HTML, functions and views, and its own access. */
  createTopLevelApp(data: LocalSnapshot, target: SpaceTarget): Created;
  createTopLevelTable(data: LocalSnapshot, target: SpaceTarget): Created;
  /** A new page, table, conversation, agent or app inside `parent`, at the end of its children. */
  createChildPage(data: LocalSnapshot, parent: StoredBlock, type?: ChildType): Created;
  /** A new view of a table (`tableId`), with no filter; its id. */
  createView(
    data: LocalSnapshot,
    tableId: string,
    name: string,
    options?: { viewType?: "grid" | "board" | "list" | "calendar" | "gallery" | "timeline" | "html"; html?: string },
  ): Created;
  createBlock(data: LocalSnapshot, text: string, type: BlockType): Effect.Effect<CreateBlockResult, ClientError>;
  createBlockAfter(data: LocalSnapshot, afterBlock: StoredBlock, text: string, type: BlockType): Effect.Effect<CreateBlockResult, ClientError>;
  createChildBlock(data: LocalSnapshot, parent: StoredBlock, text: string, type: BlockType): Effect.Effect<CreateBlockResult, ClientError>;
  /** Loads the text CRDT ahead of the first edit, so focusing a block doesn't wait for it. */
  readonly preloadTextEditing: Effect.Effect<void>;
  openLiveText(block: StoredBlock, pageId: string): Effect.Effect<LiveText, TextError>;
  saveLiveText(data: LocalSnapshot, blockId: string): Edit;
  /** Replaces a block's text from a plain input (renaming a conversation), as a diff that merges. */
  updateText(data: LocalSnapshot, blockId: string, value: string): Edit;
  changeType(data: LocalSnapshot, blockId: string, type: BlockType): Edit;
  updateProperties(data: LocalSnapshot, blockId: string, properties: Record<string, unknown>): Edit;
  toggleTodo(data: LocalSnapshot, blockId: string, properties: Record<string, unknown>): Edit;
  /** Deletes a block; `focusAfter` is where redoing the deletion puts the caret. */
  deleteBlock(data: LocalSnapshot, blockId: string, parentId: string, focusAfter?: UndoFocus): Edit;
  /**
   * Splits, joins and undo for block text. Each records one undo entry (undo itself moves one) and
   * returns where the caret goes.
   */
  runBlockTextCommand(data: LocalSnapshot, command: BlockTextCommand): Effect.Effect<{ snapshot: LocalSnapshot | null; focus: UndoFocus | null }, ClientError>;
  deletePage(data: LocalSnapshot, page: StoredBlock, sidebarItemId: string | null): Edit;
  /** Moves blocks together, in the order given, before or after `target`; one undo entry. */
  moveBlocks(data: LocalSnapshot, blocks: StoredBlock[], target: StoredBlock, position: "before" | "after"): Edit;
  /** Deletes blocks (none inside another of them); one undo entry. */
  deleteBlocks(data: LocalSnapshot, blocks: StoredBlock[]): Edit;
  moveSidebarItem(data: LocalSnapshot, itemIds: string[]): Edit;
  /** Pins a page to the end of the user's Favorites. */
  addFavorite(data: LocalSnapshot, pageId: string, position: number): Edit;
  removeSidebarItem(data: LocalSnapshot, itemId: string): Edit;
  /** The order of the sidebar's sections and the hidden ones (`sidebarLayout.mjs`). */
  setSidebarLayout(data: LocalSnapshot, layout: SidebarLayout): Edit;
  movePageInTree(
    data: LocalSnapshot,
    page: StoredBlock,
    target: StoredBlock,
    position: "before" | "after" | "inside",
    sourceSidebarItemId: string | null,
    targetSidebarItemId: string | null,
    targetSidebarItemIds: string[],
  ): Edit;
}>()("web/client/Pages") {
  static readonly layer = Layer.effect(
    Pages,
    Effect.gen(function* () {
      const { app } = yield* AppState;
      const access = yield* Access;
      const localDb = yield* LocalDb;
      const shownPages = yield* ShownPages;
      const sync = yield* Sync;

      const crdt = <A>(run: () => Promise<A>) =>
        Effect.tryPromise({ try: run, catch: (err) => new TextError({ message: errorMessage(err) }) });
      const blockText = (id: string, text: string | TextSpan[]) => crdt(() => newBlockText(id, text));

      const submit = (data: LocalSnapshot, operations: Operation[], options?: TransactionOptions) =>
        sync.submitLocalTransaction(data.workspace.id, data.actor.id, data.root.id, operations, options).pipe(
          Effect.map((result) => result.snapshot),
        );

      const sidebarPointer = (data: LocalSnapshot) => ({ table: "sidebar" as const, id: data.workspace.id, workspaceId: data.workspace.id });

      const recordTextChange = (data: LocalSnapshot, change: { blockId: string; caretBefore: number; caretAfter: number }) =>
        recordUndo(data.root.id, {
          steps: [{ kind: "text", blockId: change.blockId }],
          focusUndo: { blockId: change.blockId, offset: change.caretBefore },
          focusRedo: { blockId: change.blockId, offset: change.caretAfter },
        });

      /** Closes typing in progress into undo entries, so a following action is its own entry. */
      const recordPendingText = (data: LocalSnapshot) => {
        for (const change of endAllLiveChanges()) recordTextChange(data, change);
      };

      const createTopLevelStructuralBlock = (data: LocalSnapshot, type: "page" | "conversation" | "agent" | "app", title: string, target: SpaceTarget) =>
        Effect.gen(function* () {
          const id = crypto.randomUUID();
          const titleText = yield* blockText(id, title);
          const operations: Operation[] = [
            {
              command: "set",
              pointer: blockPointer(id, data.workspace.id),
              path: [],
              args: {
                id,
                type,
                workspace_id: data.workspace.id,
                space_id: target.spaceId,
                parent_id: null,
                alive: true,
                children: [],
                properties: {},
                textState: titleText.textState,
              },
            },
            ...privatePage(data, target, id),
          ];
          const snapshot = yield* submit(data, operations, {
            required: [{ scopeType: "space", scopeId: target.spaceId, capability: "create_resource" }],
            textResults: [titleText.result],
          });
          return { pageId: id, snapshot };
        });

      /** A new table's default view of all its rows. */
      const tableContents = (data: LocalSnapshot, tableId: string) =>
        Effect.gen(function* () {
          const tableViewId = crypto.randomUUID();
          const tableViewText = yield* blockText(tableViewId, "All rows");
          const operations: Operation[] = [
            {
              command: "set",
              pointer: blockPointer(tableViewId, data.workspace.id),
              path: [],
              args: {
                id: tableViewId,
                type: "table_view",
                workspace_id: data.workspace.id,
                alive: true,
                children: [],
                properties: { tableBlockId: tableId, viewType: "grid", fieldOrder: [], fieldVisibility: {}, filter: {}, sort: [] },
                textState: tableViewText.textState,
              },
            },
            { command: "setParent", pointer: blockPointer(tableViewId, data.workspace.id), path: [], args: { parentId: tableId } },
            {
              command: "insertChildrenAfter",
              pointer: blockPointer(tableId, data.workspace.id),
              path: ["children"],
              args: { ids: [tableViewId] },
            },
          ];
          return { operations, textResults: [tableViewText.result] };
        });

      const privatePage = (data: LocalSnapshot, target: SpaceTarget, pageBlockId: string): Operation[] =>
        target.personal
          ? [{
              command: "sidebarAddPrivatePage",
              pointer: sidebarPointer(data),
              path: [],
              args: { itemId: crypto.randomUUID(), pageBlockId, rank: `a${Date.now()}` },
            }]
          : [];

      const createBlockWithParent = (data: LocalSnapshot, parentId: string, afterId: string | undefined, text: string, type: BlockType) =>
        Effect.gen(function* () {
          const id = crypto.randomUUID();
          const initialText = text.trim() ? yield* blockText(id, text) : null;
          const operations: Operation[] = [
            {
              command: "set",
              pointer: blockPointer(id, data.workspace.id),
              path: [],
              args: {
                id,
                type,
                workspace_id: data.workspace.id,
                alive: true,
                children: [],
                properties: defaultProperties(type),
                ...(initialText ? { textState: initialText.textState } : {}),
              },
            },
            { command: "setParent", pointer: blockPointer(id, data.workspace.id), path: [], args: { parentId } },
            {
              command: "insertChildrenAfter",
              pointer: blockPointer(parentId, data.workspace.id),
              path: ["children"],
              args: afterId ? { ids: [id], afterId } : { ids: [id] },
            },
          ];
          const snapshot = yield* submit(data, operations, { textResults: initialText ? [initialText.result] : [] });
          return { blockId: id, snapshot };
        });

      const submitTextCommand = (data: LocalSnapshot, entry: UndoEntry, operations: Operation[], textResults: TextResult[]) =>
        Effect.gen(function* () {
          recordUndo(data.root.id, entry);
          const snapshot = yield* submit(data, operations, { textResults });
          return { snapshot, focus: entry.focusRedo as UndoFocus | null };
        });

      const splitBlock = (data: LocalSnapshot, block: StoredBlock, offset: number, paragraphs: TextSpan[][]) =>
        Effect.gen(function* () {
          recordPendingText(data);
          const live = yield* sync.openLiveText(block, data.root.id);
          const [first = [], ...rest] = paragraphs;
          insertLiveSpans(live, offset, first);
          const tail = cutLiveText(live, offset + spansLength(first));
          const change = endLiveChange(block.id);
          const edit = yield* crdt(() => takeLiveEdit(block.id));

          const parentId = block.parentId ?? data.root.id;
          const type = CONTINUING_TYPES.includes(block.type) ? block.type : "text";
          const contents = (rest.length > 0 ? rest : [[]]).map((spans, index, all) => (index === all.length - 1 ? [...spans, ...tail] : spans));
          const created = yield* Effect.forEach(contents, (spans) =>
            Effect.gen(function* () {
              const id = crypto.randomUUID();
              return { id, text: spans.length > 0 ? yield* blockText(id, spans) : null };
            }),
          );

          const operations: Operation[] = edit ? [textUpdateOperation(data, block.id, edit.update)] : [];
          const redo: Operation[] = [];
          const undo: Operation[] = [];
          let afterId = block.id;
          for (const { id, text } of created) {
            operations.push(
              {
                command: "set",
                pointer: blockPointer(id, data.workspace.id),
                path: [],
                args: { id, type, workspace_id: data.workspace.id, alive: true, children: [], properties: defaultProperties(type), ...(text ? { textState: text.textState } : {}) },
              },
              { command: "setParent", pointer: blockPointer(id, data.workspace.id), path: [], args: { parentId } },
              { command: "listAfter", pointer: blockPointer(parentId, data.workspace.id), path: ["children"], args: { id, afterId } },
            );
            redo.push(
              { command: "update", pointer: blockPointer(id, data.workspace.id), path: [], args: { alive: true } },
              { command: "listAfter", pointer: blockPointer(parentId, data.workspace.id), path: ["children"], args: { id, afterId } },
            );
            undo.push(...removalOperations(data, id, parentId));
            afterId = id;
          }

          const last = created[created.length - 1];
          return yield* submitTextCommand(
            data,
            {
              steps: [...(change ? [{ kind: "text" as const, blockId: block.id }] : []), { kind: "ops", undo, redo }],
              focusUndo: { blockId: block.id, offset },
              focusRedo: { blockId: last.id, offset: spansLength(contents[contents.length - 1]) - spansLength(tail) },
            },
            operations,
            [...(edit ? [edit.result] : []), ...created.flatMap(({ text }) => (text ? [text.result] : []))],
          );
        });

      const insertBlockBefore = (data: LocalSnapshot, block: StoredBlock) =>
        Effect.suspend(() => {
          recordPendingText(data);
          const id = crypto.randomUUID();
          const parentId = block.parentId ?? data.root.id;
          const type = CONTINUING_TYPES.includes(block.type) ? block.type : "text";
          const place: Operation = { command: "listBefore", pointer: blockPointer(parentId, data.workspace.id), path: ["children"], args: { id, beforeId: block.id } };

          return submitTextCommand(
            data,
            {
              steps: [{
                kind: "ops",
                undo: removalOperations(data, id, parentId),
                redo: [{ command: "update", pointer: blockPointer(id, data.workspace.id), path: [], args: { alive: true } }, place],
              }],
              focusUndo: { blockId: block.id, offset: 0 },
              focusRedo: { blockId: block.id, offset: 0 },
            },
            [
              {
                command: "set",
                pointer: blockPointer(id, data.workspace.id),
                path: [],
                args: { id, type, workspace_id: data.workspace.id, alive: true, children: [], properties: defaultProperties(type) },
              },
              { command: "setParent", pointer: blockPointer(id, data.workspace.id), path: [], args: { parentId } },
              place,
            ],
            [],
          );
        });

      const joinBlocks = (data: LocalSnapshot, block: StoredBlock, into: StoredBlock) =>
        Effect.gen(function* () {
          recordPendingText(data);
          // Send the block's unsaved edits before it goes, so the server has its whole text.
          yield* sync.saveLiveText(data, block.id);
          const [blockLive, intoLive] = yield* Effect.all([sync.openLiveText(block, data.root.id), sync.openLiveText(into, data.root.id)], {
            concurrency: "unbounded",
          });

          const joinAt = liveLength(intoLive);
          insertLiveSpans(intoLive, joinAt, liveSpans(blockLive));
          const change = endLiveChange(into.id);
          const edit = yield* crdt(() => takeLiveEdit(into.id));
          const parentId = block.parentId ?? data.root.id;

          return yield* submitTextCommand(
            data,
            {
              steps: [
                ...(change ? [{ kind: "text" as const, blockId: into.id }] : []),
                { kind: "ops", undo: restoreOperations(data, block.id, parentId), redo: removalOperations(data, block.id, parentId) },
              ],
              focusUndo: { blockId: block.id, offset: 0 },
              focusRedo: { blockId: into.id, offset: joinAt },
            },
            [...(edit ? [textUpdateOperation(data, into.id, edit.update)] : []), ...removalOperations(data, block.id, parentId)],
            edit ? [edit.result] : [],
          );
        });

      const undoOrRedo = (data: LocalSnapshot, direction: "undo" | "redo") =>
        Effect.gen(function* () {
          recordPendingText(data);
          const entry = takeUndoEntry(data.root.id, direction);
          if (!entry) return { snapshot: null, focus: null };

          const operations: Operation[] = [];
          const textResults: TextResult[] = [];
          for (const step of direction === "undo" ? [...entry.steps].reverse() : entry.steps) {
            if (step.kind === "ops") {
              operations.push(...(direction === "undo" ? step.undo : step.redo));
              continue;
            }
            undoLiveChange(step.blockId, direction);
            const edit = yield* crdt(() => takeLiveEdit(step.blockId));
            if (edit) {
              operations.push(textUpdateOperation(data, step.blockId, edit.update));
              textResults.push(edit.result);
            }
          }

          const snapshot = operations.length > 0 ? yield* submit(data, operations, { textResults }) : null;
          return { snapshot, focus: direction === "undo" ? entry.focusUndo : entry.focusRedo };
        });

      return Pages.of({
        recentPages: (limit = 20) => localDb.recentPages(limit),
        sections: (workspaceId, userId) => localDb.loadSidebar(workspaceId, userId),
        structure: (workspaceId, actorId, ids) =>
          Effect.gen(function* () {
            const generation = yield* access.generation;
            const { blocks, access: resources } = yield* localDb.structure(workspaceId, ids);
            yield* access.applyStructure(workspaceId, actorId, resources, generation);
            return blocks;
          }),
        loadCachedPage: shownPages.get,
        createTopLevelPage: (data, target) => createTopLevelStructuralBlock(data, "page", "Untitled", target),
        createTopLevelConversation: (data, target) => createTopLevelStructuralBlock(data, "conversation", "Untitled conversation", target),
        createTopLevelAgent: (data, target) => createTopLevelStructuralBlock(data, "agent", "Untitled agent", target),
        createTopLevelApp: (data, target) => createTopLevelStructuralBlock(data, "app", "Untitled app", target),
        createTopLevelTable: (data, target) =>
          Effect.gen(function* () {
            const tableId = crypto.randomUUID();
            const tableText = yield* blockText(tableId, "Untitled table");
            const contents = yield* tableContents(data, tableId);
            const operations: Operation[] = [
              {
                command: "set",
                pointer: blockPointer(tableId, data.workspace.id),
                path: [],
                args: {
                  id: tableId,
                  type: "table",
                  workspace_id: data.workspace.id,
                  space_id: target.spaceId,
                  parent_id: null,
                  alive: true,
                  children: [],
                  properties: {},
                  textState: tableText.textState,
                },
              },
              ...contents.operations,
              ...privatePage(data, target, tableId),
            ];

            const snapshot = yield* submit(data, operations, {
              required: [{ scopeType: "space", scopeId: target.spaceId, capability: "create_resource" }],
              textResults: [tableText.result, ...contents.textResults],
            });
            return { pageId: tableId, snapshot };
          }),
        createView: (data, tableId, name, options) =>
          Effect.gen(function* () {
            const id = crypto.randomUUID();
            const text = yield* blockText(id, name);
            const allowedViewTypes = new Set(["grid", "board", "list", "calendar", "gallery", "timeline", "html"]);
            const viewType = options?.viewType && allowedViewTypes.has(options.viewType) ? options.viewType : "grid";
            const html = typeof options?.html === "string" ? options.html : "";
            const snapshot = yield* submit(data, [
              {
                command: "set",
                pointer: blockPointer(id, data.workspace.id),
                path: [],
                args: {
                  id,
                  type: "table_view",
                  workspace_id: data.workspace.id,
                  alive: true,
                  children: [],
                  properties: { tableBlockId: tableId, viewType, html, fieldOrder: [], fieldVisibility: {}, filter: {}, sort: [] },
                  textState: text.textState,
                },
              },
              { command: "setParent", pointer: blockPointer(id, data.workspace.id), path: [], args: { parentId: tableId } },
              { command: "listAfter", pointer: blockPointer(tableId, data.workspace.id), path: ["children"], args: { id } },
            ], {
              required: [{ scopeType: "resource", scopeId: tableId, capability: "edit_content" }],
              textResults: [text.result],
            });
            return { pageId: id, snapshot };
          }),
        createChildPage: (data, parent, type = "page") =>
          Effect.gen(function* () {
            const id = crypto.randomUUID();
            const afterId = parent.children.at(-1);
            const titleText = yield* blockText(id, CHILD_TITLES[type]);
            const contents = type === "table" ? yield* tableContents(data, id) : { operations: [], textResults: [] };
            const snapshot = yield* submit(data, [
              {
                command: "set",
                pointer: blockPointer(id, data.workspace.id),
                path: [],
                args: { id, type, workspace_id: data.workspace.id, alive: true, children: [], properties: {}, textState: titleText.textState },
              },
              { command: "setParent", pointer: blockPointer(id, data.workspace.id), path: [], args: { parentId: parent.id } },
              {
                command: "insertChildrenAfter",
                pointer: blockPointer(parent.id, data.workspace.id),
                path: ["children"],
                args: afterId ? { ids: [id], afterId } : { ids: [id] },
              },
              ...contents.operations,
            ], {
              required: [{ scopeType: "resource", scopeId: parent.id, capability: "create_child" }],
              textResults: [titleText.result, ...contents.textResults],
            });
            return { pageId: id, snapshot };
          }),
        createBlock: (data, text, type) => createBlockWithParent(data, data.root.id, data.root.children.at(-1), text, type),
        createBlockAfter: (data, afterBlock, text, type) =>
          createBlockWithParent(data, afterBlock.parentId ?? data.root.id, afterBlock.id, text, type),
        createChildBlock: (data, parent, text, type) => createBlockWithParent(data, parent.id, parent.children.at(-1), text, type),
        preloadTextEditing: Effect.sync(() => void textCrdt()),
        openLiveText: sync.openLiveText,
        saveLiveText: sync.saveLiveText,
        updateText: (data, blockId, value) =>
          Effect.gen(function* () {
            const state = yield* localDb.textState(blockId);
            const edit = yield* crdt(() => editPlainText(blockId, state, value));
            if (!edit) return yield* shownPages.get(data.root.id);
            return yield* submit(data, [textUpdateOperation(data, blockId, edit.update)], { textResults: [edit.result] });
          }),
        changeType: (data, blockId, type) =>
          Effect.suspend(() => {
            const block = snapshotBlock(data, blockId);
            const redo: Operation[] = [{ command: "update", pointer: blockPointer(blockId, data.workspace.id), path: [], args: { type } }];
            if (block) {
              recordPendingText(data);
              recordUndo(data.root.id, {
                steps: [{
                  kind: "ops",
                  undo: [{ command: "update", pointer: blockPointer(blockId, data.workspace.id), path: [], args: { type: block.type, properties: block.properties } }],
                  redo,
                }],
                focusUndo: { blockId, offset: "end" },
                focusRedo: { blockId, offset: "end" },
              });
            }
            return submit(data, redo);
          }),
        updateProperties: (data, blockId, properties) =>
          submit(data, [{ command: "update", pointer: blockPointer(blockId, data.workspace.id), path: [], args: { properties } }]),
        toggleTodo: (data, blockId, properties) =>
          submit(data, [{
            command: "update",
            pointer: blockPointer(blockId, data.workspace.id),
            path: [],
            args: { properties: { ...properties, checked: properties.checked !== true } },
          }]),
        deleteBlock: (data, blockId, parentId, focusAfter) =>
          Effect.suspend(() => {
            recordPendingText(data);
            recordUndo(data.root.id, {
              steps: [{ kind: "ops", undo: restoreOperations(data, blockId, parentId), redo: removalOperations(data, blockId, parentId) }],
              focusUndo: { blockId, offset: "end" },
              focusRedo: focusAfter ?? { blockId: parentId, offset: "end" },
            });
            return submit(data, removalOperations(data, blockId, parentId));
          }),
        runBlockTextCommand: (data, command) => {
          switch (command.kind) {
            case "split":
              return splitBlock(data, command.block, command.offset, command.paragraphs);
            case "insertBefore":
              return insertBlockBefore(data, command.block);
            case "join":
              return joinBlocks(data, command.block, command.into);
            case "undo":
            case "redo":
              return undoOrRedo(data, command.kind);
          }
        },
        deletePage: (data, page, sidebarItemId) => {
          const operations: Operation[] = [
            // A table's views live inside it and may not outlive it.
            ...(page.type === "table"
              ? page.children.map((childId): Operation => ({ command: "update", pointer: blockPointer(childId, data.workspace.id), path: [], args: { alive: false } }))
              : []),
            { command: "update", pointer: blockPointer(page.id, data.workspace.id), path: [], args: { alive: false } },
          ];
          if (page.parentId) {
            operations.push({ command: "listRemove", pointer: blockPointer(page.parentId, data.workspace.id), path: ["children"], args: { id: page.id } });
          }
          if (sidebarItemId) {
            operations.push({ command: "sidebarRemoveItem", pointer: sidebarPointer(data), path: [], args: { itemId: sidebarItemId } });
          }
          return submit(data, operations, { required: [{ scopeType: "resource", scopeId: page.id, capability: "delete_content" }] });
        },
        moveBlocks: (data, blocks, target, position) =>
          Effect.suspend(() => {
            const moved = blocks.filter((block) => block.id !== target.id);
            if (moved.length === 0) return Effect.succeed(data);
            const targetParentId = target.parentId ?? data.root.id;
            const redo: Operation[] = [];
            moved.forEach((block, index) => {
              redo.push(...reparentOperations(data, block.id, block.parentId ?? data.root.id, targetParentId));
              const parent = blockPointer(targetParentId, data.workspace.id);
              redo.push(
                position === "before"
                  ? { command: "listBefore", pointer: parent, path: ["children"], args: { id: block.id, beforeId: target.id } }
                  : { command: "listAfter", pointer: parent, path: ["children"], args: { id: block.id, afterId: index === 0 ? target.id : moved[index - 1].id } },
              );
            });
            // Back in the order they were in, each after the sibling before it (restored already
            // when it was moved too), the first of its parent at the start.
            const undo = documentOrder(data, moved).flatMap((block): Operation[] => {
              const parentId = block.parentId ?? data.root.id;
              const siblings = snapshotBlock(data, parentId)?.children ?? [];
              const afterId = siblings[siblings.indexOf(block.id) - 1];
              const parent = blockPointer(parentId, data.workspace.id);
              return [
                ...reparentOperations(data, block.id, targetParentId, parentId),
                afterId
                  ? { command: "listAfter", pointer: parent, path: ["children"], args: { id: block.id, afterId } }
                  : { command: "listBefore", pointer: parent, path: ["children"], args: { id: block.id } },
              ];
            });
            recordPendingText(data);
            recordUndo(data.root.id, {
              steps: [{ kind: "ops", undo, redo }],
              focusUndo: null,
              focusRedo: null,
            });
            return submit(data, redo);
          }),
        deleteBlocks: (data, blocks) =>
          Effect.suspend(() => {
            if (blocks.length === 0) return Effect.succeed(data);
            const ordered = documentOrder(data, blocks);
            const redo = ordered.flatMap((block) => removalOperations(data, block.id, block.parentId ?? data.root.id));
            const undo = ordered.flatMap((block): Operation[] => {
              const parentId = block.parentId ?? data.root.id;
              const siblings = snapshotBlock(data, parentId)?.children ?? [];
              const afterId = siblings[siblings.indexOf(block.id) - 1];
              const parent = blockPointer(parentId, data.workspace.id);
              return [
                { command: "update", pointer: blockPointer(block.id, data.workspace.id), path: [], args: { alive: true } },
                afterId
                  ? { command: "listAfter", pointer: parent, path: ["children"], args: { id: block.id, afterId } }
                  : { command: "listBefore", pointer: parent, path: ["children"], args: { id: block.id } },
              ];
            });
            recordPendingText(data);
            recordUndo(data.root.id, {
              steps: [{ kind: "ops", undo, redo }],
              focusUndo: null,
              focusRedo: null,
            });
            return submit(data, redo);
          }),
        addFavorite: (data, pageId, position) =>
          submit(
            data,
            [{ command: "sidebarAddFavorite", pointer: sidebarPointer(data), path: [], args: { itemId: crypto.randomUUID(), pageBlockId: pageId, rank: sidebarRank(position) } }],
            { required: [] },
          ),
        removeSidebarItem: (data, itemId) =>
          submit(data, [{ command: "sidebarRemoveItem", pointer: sidebarPointer(data), path: [], args: { itemId } }], { required: [] }),
        setSidebarLayout: (data, layout) =>
          submit(
            data,
            [{ command: "sidebarSetLayout", pointer: sidebarPointer(data), path: [], args: { order: [...layout.order], hidden: [...layout.hidden] } }],
            { required: [] },
          ),
        moveSidebarItem: (data, itemIds) => {
          const persistedItemIds = itemIds.filter(isUuid);
          if (persistedItemIds.length !== itemIds.length || persistedItemIds.length === 0) return Effect.succeed(data);
          return submit(
            data,
            persistedItemIds.map((itemId, index) => ({ command: "sidebarMoveItem", pointer: sidebarPointer(data), path: [], args: { itemId, rank: sidebarRank(index) } })),
            { required: [] },
          );
        },
        movePageInTree: (data, page, target, position, sourceSidebarItemId, targetSidebarItemId, targetSidebarItemIds) =>
          Effect.gen(function* () {
            if (page.id === target.id) return data;
            if (page.spaceId !== target.spaceId) return yield* new Refused({ message: "Move the page to another space from Permissions first" });
            // Its offline merge would go into one page and leave the other.
            if (app.getState().sync.connection === "offline") return yield* new Refused({ message: "Pages can't be moved while offline" });

            const operations: Operation[] = [];
            const newParentId = position === "inside" ? target.id : target.parentId;
            const oldParentId = page.parentId;

            if (oldParentId && oldParentId !== newParentId) {
              operations.push({ command: "listRemove", pointer: blockPointer(oldParentId, data.workspace.id), path: ["children"], args: { id: page.id } });
            }
            if (oldParentId !== newParentId && newParentId) {
              operations.push({ command: "setParent", pointer: blockPointer(page.id, data.workspace.id), path: [], args: { parentId: newParentId } });
            } else if (oldParentId !== newParentId) {
              operations.push({ command: "update", pointer: blockPointer(page.id, data.workspace.id), path: [], args: { parent_id: null } });
            }

            if (position === "inside") {
              operations.push({
                command: "insertChildrenAfter",
                pointer: blockPointer(target.id, data.workspace.id),
                path: ["children"],
                args: { ids: [page.id], afterId: target.children.at(-1) },
              });
            } else if (position === "before" && newParentId) {
              operations.push({ command: "listBefore", pointer: blockPointer(newParentId, data.workspace.id), path: ["children"], args: { id: page.id, beforeId: target.id } });
            } else if (newParentId) {
              operations.push({ command: "listAfter", pointer: blockPointer(newParentId, data.workspace.id), path: ["children"], args: { id: page.id, afterId: target.id } });
            }

            if (newParentId === null && (sourceSidebarItemId || targetSidebarItemId)) {
              const itemId = sourceSidebarItemId ?? crypto.randomUUID();
              const orderedIds = sourceSidebarItemId
                ? targetSidebarItemIds
                : insertSidebarItemId(targetSidebarItemIds, itemId, targetSidebarItemId, position);
              if (!sourceSidebarItemId) {
                operations.push({
                  command: "sidebarAddPrivatePage",
                  pointer: sidebarPointer(data),
                  path: [],
                  args: { itemId, pageBlockId: page.id, rank: sidebarRank(orderedIds.indexOf(itemId)) },
                });
              }
              orderedIds.forEach((sidebarItemId, index) => {
                operations.push({ command: "sidebarMoveItem", pointer: sidebarPointer(data), path: [], args: { itemId: sidebarItemId, rank: sidebarRank(index) } });
              });
            } else if (sourceSidebarItemId) {
              operations.push({ command: "sidebarRemoveItem", pointer: sidebarPointer(data), path: [], args: { itemId: sourceSidebarItemId } });
            }

            return yield* submit(data, operations, {
              required: [
                { scopeType: "resource", scopeId: page.id, capability: "edit_content" },
                ...(position === "inside"
                  ? [{ scopeType: "resource" as const, scopeId: target.id, capability: "create_child" as const }]
                  : target.parentId
                    ? [{ scopeType: "resource" as const, scopeId: target.parentId, capability: "edit_content" as const }]
                    : []),
              ],
            });
          }),
      });
    }),
  );
}

function snapshotBlock(data: LocalSnapshot, blockId: string): StoredBlock | undefined {
  return blockId === data.root.id ? data.root : data.blocks.find((block) => block.id === blockId);
}

function textUpdateOperation(data: LocalSnapshot, blockId: string, update: string): Operation {
  return { command: "textUpdate", pointer: blockPointer(blockId, data.workspace.id), path: [], args: { update } };
}

function spansLength(spans: TextSpan[]): number {
  return spans.reduce((length, span) => length + span.insert.length, 0);
}

function removalOperations(data: LocalSnapshot, blockId: string, parentId: string): Operation[] {
  return [
    { command: "update", pointer: blockPointer(blockId, data.workspace.id), path: [], args: { alive: false } },
    { command: "listRemove", pointer: blockPointer(parentId, data.workspace.id), path: ["children"], args: { id: blockId } },
  ];
}

/** Takes a block out of `fromId` into `toId`'s children, when they differ. */
function reparentOperations(data: LocalSnapshot, blockId: string, fromId: string, toId: string): Operation[] {
  if (fromId === toId) return [];
  return [
    { command: "listRemove", pointer: blockPointer(fromId, data.workspace.id), path: ["children"], args: { id: blockId } },
    { command: "setParent", pointer: blockPointer(blockId, data.workspace.id), path: [], args: { parentId: toId } },
  ];
}

/** The blocks in the page's order, from the top. */
function documentOrder(data: LocalSnapshot, blocks: StoredBlock[]): StoredBlock[] {
  const byId = new Map([data.root, ...data.blocks].map((block) => [block.id, block]));
  const order = new Map<string, number>();
  const visit = (id: string) => {
    order.set(id, order.size);
    for (const child of byId.get(id)?.children ?? []) visit(child);
  };
  visit(data.root.id);
  return [...blocks].sort((left, right) => (order.get(left.id) ?? 0) - (order.get(right.id) ?? 0));
}

/** Brings a block back to where it is in `data` now: after its previous sibling, else before its next. */
function restoreOperations(data: LocalSnapshot, blockId: string, parentId: string): Operation[] {
  const siblings = snapshotBlock(data, parentId)?.children ?? [];
  const index = siblings.indexOf(blockId);
  const afterId = index > 0 ? siblings[index - 1] : undefined;
  const beforeId = index >= 0 && !afterId ? siblings[index + 1] : undefined;
  const parent = blockPointer(parentId, data.workspace.id);
  return [
    { command: "update", pointer: blockPointer(blockId, data.workspace.id), path: [], args: { alive: true } },
    beforeId
      ? { command: "listBefore", pointer: parent, path: ["children"], args: { id: blockId, beforeId } }
      : { command: "listAfter", pointer: parent, path: ["children"], args: afterId ? { id: blockId, afterId } : { id: blockId } },
  ];
}

export type ChildType = "page" | "table" | "conversation" | "agent" | "app";

const CHILD_TITLES: Record<ChildType, string> = {
  page: "Untitled",
  table: "Untitled table",
  conversation: "Untitled conversation",
  agent: "Untitled agent",
  app: "Untitled app",
};

function sidebarRank(index: number): string {
  return `a${String((index + 1) * 1000).padStart(8, "0")}`;
}

function insertSidebarItemId(itemIds: string[], itemId: string, targetItemId: string | null, position: "before" | "after" | "inside"): string[] {
  if (!targetItemId || position === "inside") return [...itemIds, itemId];
  const index = itemIds.indexOf(targetItemId);
  if (index === -1) return [...itemIds, itemId];
  const insertIndex = position === "before" ? index : index + 1;
  return [...itemIds.slice(0, insertIndex), itemId, ...itemIds.slice(insertIndex)];
}

function isUuid(value: string): boolean {
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);
}

export function defaultProperties(type: BlockType): Record<string, unknown> {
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
      return { tableBlockId: null, viewType: "grid", fieldOrder: [], fieldVisibility: {}, filter: {}, sort: [] };
    case "database_view":
      return { viewId: null };
    case "html":
      return { html: "" };
    case "embed":
      return { url: "", height: null, width: null, caption: "" };
    case "app":
      return { html: "", functions: "", views: [] };
    case "app_embed":
      return { appId: null };
    case "image":
      return { fileAssetId: null, caption: "", altText: "", width: null };
    case "file":
      return { fileAssetId: null, caption: "" };
    default:
      return {};
  }
}
