import type { LocalSnapshot, StoredActor, StoredBlock } from "db-js";
import type { BlockType } from "protocol-js";
import { DateTime } from "luxon";
import React from "react";
import { createPortal } from "react-dom";
import { appIcons } from "../icons";
import { useNarrow } from "../narrow";
import { createNearViewport, NearViewportContext, scrollParent, useSeen } from "../nearViewport";
import { numberedListPosition } from "../numberedLists";
import { createEditorStore, EditorStoreContext, useEditorStore, useEditorStoreApi, type EditorStoreApi, type VisibleBlock } from "../editorStore";
import {
  relationSelectValue,
  relationTargetIdsFromSelection,
  shouldShowEmptyRelationOption,
} from "../relationSelect.mjs";
import {
  agentService,
  errorMessage,
  fileService,
  joinPagePresence,
  notificationService,
  pageService,
  peopleService,
  permissionService,
  liveTableGroups,
  liveTableRows,
  subscribePageChannel,
  syncService,
  tableService,
  tableSyncService,
  type BlockTextCommand,
  type FileDownloadInfo,
  type PagePeer,
  type PeerCursor,
  type PersonCard,
  type TableField,
  type TableFilter,
  type TableGroupBucket,
  type TableGroupsResponse,
  type TableOrder,
  type TableSyncResponse,
  type TableStructure,
  type IndexSpec,
  type UsableView,
  type ViewState,
} from "../services";
import type { UndoFocus } from "../pageUndo";
import { beforeRowIdForDrop } from "../tableRowOrdering.mjs";
import { beforeFieldIdForDrop } from "../tableColumnOrdering.mjs";
import { createInlineTableRow } from "../inlineRowCreation.mjs";
import { colorAttributes } from "../colors.mjs";
import { tokenizePlainTextUrls } from "../conversationHelpers.mjs";
import {
  clampColumnWidth,
  coercePastedCellValue,
  computeGridColumnLayout,
  computeVirtualWindow,
  fieldWidthPx,
  isCellInRange,
  nextGridCell,
  normalizeCellRange,
  normalizeColumnWidths,
  normalizeFrozenColumns,
  parseTsvClipboard,
  SELECTION_COLUMN_WIDTH,
  serializeRangeToTsv,
  viewIdFromSearch,
  type GridCoord,
} from "../tableGrid.mjs";
import { BOARD_GROUPABLE_TYPES } from "../tableLayouts.mjs";
import { usePageOpening } from "../pageOpening";
import { DATE_FORMAT_OPTIONS, formatDateCellDisplay } from "../datePicker.mjs";
import { AppIcon } from "./AppIcon";
import { CellConflictMarker } from "./CellConflictMarker";
import { FileBlock } from "./FileBlock";
import { DateTimePicker } from "./DateTimePicker";
import { ColorPickerButton } from "./ColorPicker";
import { IconPickerPopover } from "./IconPicker";
import { PageIcon } from "./PageIcon";
import { firstGrapheme, graphemes, parseIcon } from "../pageIcon.mjs";
import { Autocomplete, Input, Menu as AriaMenu, SearchField } from "react-aria-components";
import { AnchoredPanel, Menu, MenuGroup, MenuItem, MenuSeparator, Modal, Submenu, TriggerButton } from "./overlays";
import { BlockAgentMarker } from "./PageAgentPanel";
import { useAgentStore } from "../agentStore";
import { useAppStore } from "../appStore";
import { useCellDraft, type Saved } from "../cellDraft";
import { useUnsentStore } from "../unsentStore";
import { hasCapability } from "../authorization";
import { PageLink } from "./PageLink";
import { TaskTableDialog } from "./TaskTableSettings";
import { TaskSubtasksSection } from "./TaskSubtasksSection";
import { ViewSettings } from "./ViewSettings";
import { IndexDialog, IndexIndicator, useIndexCheck } from "./ViewIndexes";
import { bothFilters, completePart, ViewQueryBar, type ViewQueryPatch } from "./ViewQueryBar";
import type { ViewQuery } from "../client/Tables";
import { AppEmbed, type AppEmbedEditor } from "./AppEmbed";
import { EmbedBlock, type EmbedEditor } from "./EmbedBlock";
import { resolveEmbedUrl } from "../embedUrl.mjs";
import { HtmlBlock } from "./HtmlBlock";
import { HtmlTableView } from "./HtmlTableView";
import { BoardTableView, GalleryTableView, ListTableView } from "./TableLayouts";
import { CalendarTableView, TimelineTableView } from "./TableDateLayouts";
import { DEFAULT_HTML_TABLE_VIEW } from "../tableHtmlBridge.mjs";
import {
  normalizeCalendarRange,
  normalizeCardSize,
  normalizeTimelineScale,
  normalizeViewType,
  type TableViewType,
} from "../tableLayouts.mjs";
import { RichTextEditor, type BlockShortcut, type RemoteCursor, type RichTextApi } from "./RichText";

const blockOptions: Array<{ type: BlockType; label: string; icon: typeof appIcons.text }> = [
  { type: "text", label: "Text", icon: appIcons.text },
  { type: "heading_1", label: "Heading 1", icon: appIcons.text },
  { type: "heading_2", label: "Heading 2", icon: appIcons.text },
  { type: "heading_3", label: "Heading 3", icon: appIcons.text },
  { type: "heading_4", label: "Heading 4", icon: appIcons.text },
  { type: "bullet_list", label: "Bullet list", icon: appIcons.columns },
  { type: "numbered_list", label: "Numbered list", icon: appIcons.columns },
  { type: "todo", label: "Todo", icon: appIcons.checkboxList },
  { type: "code", label: "Code", icon: appIcons.code },
  { type: "quote", label: "Quote", icon: appIcons.quote },
  { type: "divider", label: "Divider", icon: appIcons.minus },
  { type: "callout", label: "Callout", icon: appIcons.conversation },
  { type: "database_view", label: "Table view", icon: appIcons.table },
  { type: "embed", label: "Embed", icon: appIcons.externalLink },
  { type: "html", label: "HTML", icon: appIcons.code },
  { type: "app_embed", label: "App", icon: appIcons.window },
  { type: "image", label: "Image", icon: appIcons.image },
  { type: "file", label: "File", icon: appIcons.upload },
];

type UserFieldType = Exclude<TableField["type"], "title" | "created_time" | "created_by" | "last_edited_time" | "unique_id">;

const tableFieldTypes: Array<{ type: UserFieldType; label: string }> = [
  { type: "text", label: "text" },
  { type: "number", label: "number" },
  { type: "boolean", label: "checkbox" },
  { type: "datetime", label: "date" },
  { type: "select", label: "select" },
  { type: "multi_select", label: "multi-select" },
  { type: "status", label: "status" },
  { type: "person", label: "person" },
  { type: "file", label: "file" },
  { type: "relation", label: "relation" },
  { type: "rollup", label: "rollup" },
];

function defaultFieldConfig(type: UserFieldType): Record<string, unknown> {
  switch (type) {
    case "number": return { format: "number" };
    case "datetime": return { dateFormat: "iso", includeTime: false };
    case "relation": return { cardinality: "many" };
    case "rollup": return { aggregation: "count" };
    case "text":
    case "boolean":
    case "select": return {};
    case "multi_select": return {};
    case "status": return {};
    case "person": return { cardinality: "many" };
    case "file": return { cardinality: "many" };
  }
}

const systemFieldTypes = new Set<TableField["type"]>(["created_time", "created_by", "last_edited_time", "unique_id"]);

const systemFieldLabels: Partial<Record<TableField["type"], string>> = {
  created_time: "created time",
  created_by: "created by",
  last_edited_time: "last edited time",
  unique_id: "unique ID",
};

function tablePropertyIcon(type: TableField["type"]): typeof appIcons.text {
  switch (type) {
    case "title": return appIcons.page;
    case "number": return appIcons.hashtag;
    case "boolean": return appIcons.check;
    case "datetime": return appIcons.calendar;
    case "select": return appIcons.radioList;
    case "multi_select": return appIcons.checkboxList;
    case "status": return appIcons.listBox;
    case "person": return appIcons.user;
    case "file": return appIcons.image;
    case "relation": return appIcons.link;
    case "rollup": return appIcons.analytics;
    case "created_time": return appIcons.clock;
    case "created_by": return appIcons.user;
    case "last_edited_time": return appIcons.edit;
    case "unique_id": return appIcons.barcode;
    case "text": return appIcons.text;
  }
}

const rollupBaseAggregations = [
  "show_original", "show_unique", "count", "count_values", "count_unique",
  "count_empty", "count_not_empty", "percent_empty", "percent_not_empty",
] as const;

const rollupNumberAggregations = ["sum", "avg", "median", "min", "max", "range"] as const;
const rollupDateAggregations = ["earliest", "latest", "date_range"] as const;
const rollupPercentageOutputs = new Set(["percent_empty", "percent_not_empty"]);
const rollupNumericOutputs = new Set([
  "count", "count_values", "count_unique", "count_empty", "count_not_empty",
  "percent_empty", "percent_not_empty", ...rollupNumberAggregations,
]);

const rollupAggregationLabels: Record<string, string> = {
  show_original: "show original",
  show_unique: "show unique values",
  count: "count all",
  count_values: "count values",
  count_unique: "count unique values",
  count_empty: "count empty",
  count_not_empty: "count not empty",
  percent_empty: "percent empty",
  percent_not_empty: "percent not empty",
  sum: "sum",
  avg: "average",
  median: "median",
  min: "minimum",
  max: "maximum",
  range: "range",
  earliest: "earliest date",
  latest: "latest date",
  date_range: "date range",
};

function rollupAggregations(targetType?: TableField["type"]): string[] {
  if (!targetType) return ["count"];
  const options: string[] = [...rollupBaseAggregations];
  if (targetType === "number") options.push(...rollupNumberAggregations);
  if (["datetime", "created_time", "last_edited_time"].includes(targetType ?? "")) options.push(...rollupDateAggregations);
  return options;
}

function defaultFieldVisibility(field: TableField): boolean {
  return field.defaultVisible;
}

type EditorProps = {
  data: LocalSnapshot;
  editable: boolean;
  lastError: string | null;
  pending: boolean;
  onChangeType: (block: StoredBlock, type: BlockType) => void;
  onCreateBlock: (text: string, type: BlockType) => Promise<string | null>;
  onCreateBlockAfter: (block: StoredBlock, text: string, type: BlockType) => Promise<string | null>;
  onDeleteBlock: (block: StoredBlock) => Promise<void>;
  /** Deletes blocks selected together (none inside another), as one undo entry. */
  onDeleteBlocks: (blocks: StoredBlock[]) => Promise<void>;
  /** Moves blocks together, in the order given, before or after `target`. */
  onMoveBlocks: (blocks: StoredBlock[], target: StoredBlock, position: "before" | "after") => void;
  onToggleTodo: (block: StoredBlock) => void;
  onUpdateProperties: (block: StoredBlock, properties: Record<string, unknown>) => Promise<void>;
  /** Saves the edits made in a block's live text document (`pageService.saveLiveText`). */
  onSaveText: (blockId: string) => Promise<void>;
  /** Runs a split, join or undo (`pageService.runBlockTextCommand`); resolves to where the caret goes. */
  onBlockTextCommand: (command: BlockTextCommand) => Promise<UndoFocus | null>;
  /** Runs an edit of the page and shows the page it returns. */
  onEdit: (edit: () => Promise<LocalSnapshot | null>) => Promise<void>;
};

/** Gives block text editors their live documents and a way to save them. */
const BlockTextContext = React.createContext<{
  openLiveText(block: StoredBlock): ReturnType<typeof pageService.openLiveText>;
  save(blockId: string): Promise<void>;
  /** Runs the command, then moves the caret where it says. */
  run(command: BlockTextCommand): Promise<void>;
  /** Shares this tab's cursor in a block; `null` ends editing that block. */
  sendCursor(blockId: string, cursor: Omit<PeerCursor, "blockId"> | null): void;
  /** People who can see the page, for `@` mentions. */
  searchPeople(query: string, signal: AbortSignal): Promise<PersonCard[]>;
} | null>(null);

/** The editor that last had focus inside it; it takes undo when nothing is focused. */
let lastUsedEditor: HTMLDivElement | null = null;

const NO_PEERS: PagePeer[] = [];

const PEER_COLORS = ["#e03e3e", "#d9730d", "#0f7b6c", "#0b6e99", "#6940a5", "#ad1a72", "#64473a", "#c29343"];

/** A stable colour per user, the same in every tab. */
function peerColor(userId: string): string {
  let hash = 0;
  for (const char of userId) hash = (hash * 31 + char.charCodeAt(0)) | 0;
  return PEER_COLORS[Math.abs(hash) % PEER_COLORS.length];
}

function useBlockText() {
  const context = React.useContext(BlockTextContext);
  if (!context) throw new Error("BlockTextContext is missing");
  return context;
}

export function Editor({
  ...props
}: EditorProps) {
  const [store] = React.useState(createEditorStore);
  const [nearViewport] = React.useState(createNearViewport);
  return (
    <EditorStoreContext.Provider value={store}>
      <NearViewportContext.Provider value={nearViewport}>
        <EditorContent {...props} />
      </NearViewportContext.Provider>
    </EditorStoreContext.Provider>
  );
}

function EditorContent({
  data,
  editable,
  lastError,
  pending,
  onChangeType,
  onCreateBlock,
  onCreateBlockAfter,
  onDeleteBlock,
  onDeleteBlocks,
  onMoveBlocks,
  onToggleTodo,
  onUpdateProperties,
  onSaveText,
  onBlockTextCommand,
  onEdit,
}: EditorProps) {
  const editorStore = useEditorStoreApi();
  const setSnapshot = useEditorStore((state) => state.setSnapshot);
  const visibleBlocks = useEditorStore((state) => state.visibleBlocks);
  const shownRows = useShownRows();
  const [dropTarget, setDropTarget] = React.useState<{ id: string; position: "before" | "after" } | null>(null);
  // A page known only from the workspace's structure, opened offline: nothing to show or edit.
  const contentMissing = data.contentMissing === true;
  const pageDeleted = data.root.alive === false;
  const interactionDisabled = pending || !editable || contentMissing || pageDeleted;
  const narrow = useNarrow();
  const blocksRef = React.useRef<HTMLDivElement>(null);
  useLongPressBlockDrag(narrow && !interactionDisabled, blocksRef, setDropTarget, onMoveBlocks);
  const selectionBand = useBlockSelection(!narrow && !interactionDisabled, blocksRef, onDeleteBlocks);

  // Before the browser paints: rows come from the store, which would first show an empty page.
  React.useLayoutEffect(() => {
    setSnapshot(data);
  }, [data, setSnapshot]);

  // What rows need of the page (their blocks come from the editor store) and handlers that stay
  // the same functions: an edit renders only the rows it changed.
  const rowData = React.useMemo(
    () => data,
    [data.root.id, data.root.parentId, data.root.type, data.workspace.id, data.actor.id, data.contentMissing],
  );
  const handlers = React.useRef({ onChangeType, onCreateBlockAfter, onDeleteBlock, onDeleteBlocks, onToggleTodo, onUpdateProperties });
  handlers.current = { onChangeType, onCreateBlockAfter, onDeleteBlock, onDeleteBlocks, onToggleTodo, onUpdateProperties };
  const rowHandlers = React.useMemo(
    () => ({
      onChangeType: (block: StoredBlock, type: BlockType) => handlers.current.onChangeType(block, type),
      onCreateBlockAfter: (block: StoredBlock, text: string, type: BlockType) => handlers.current.onCreateBlockAfter(block, text, type),
      onDeleteBlock: (block: StoredBlock) => handlers.current.onDeleteBlock(block),
      onDeleteBlocks: (blocks: StoredBlock[]) => handlers.current.onDeleteBlocks(blocks),
      onToggleTodo: (block: StoredBlock) => handlers.current.onToggleTodo(block),
      onUpdateProperties: (block: StoredBlock, properties: Record<string, unknown>) =>
        handlers.current.onUpdateProperties(block, properties),
    }),
    [],
  );

  React.useEffect(() => {
    if (editable) pageService.preloadTextEditing();
  }, [editable]);

  const onSaveTextRef = React.useRef(onSaveText);
  onSaveTextRef.current = onSaveText;
  const onBlockTextCommandRef = React.useRef(onBlockTextCommand);
  onBlockTextCommandRef.current = onBlockTextCommand;
  const dataRef = React.useRef(data);
  dataRef.current = data;
  const editorRef = React.useRef<HTMLDivElement>(null);
  const token = useAppStore((state) => state.auth.token);
  const [peers, setPeers] = React.useState<PagePeer[]>([]);
  const presenceRef = React.useRef<ReturnType<typeof joinPagePresence> | null>(null);
  const cursorBlockRef = React.useRef<string | null>(null);

  // The page's agent sessions, shown under the blocks they started from.
  React.useEffect(() => {
    if (!token) return;
    void agentService.sessions({ pageId: data.root.id }).then((sessions) => useAgentStore.getState().putSessions(sessions)).catch(() => undefined);
  }, [token, data.root.id]);

  React.useEffect(() => {
    if (!token) return;
    const showPeers = (next: PagePeer[]) => {
      setPeers(next);
      editorStore.getState().setPeers(next);
    };
    const joined = joinPagePresence(token, data.root.id, showPeers);
    presenceRef.current = joined;
    return () => {
      joined.leave();
      presenceRef.current = null;
      showPeers([]);
    };
  }, [token, data.root.id, editorStore]);

  const blockText = React.useMemo(
    () => ({
      openLiveText: (block: StoredBlock) => pageService.openLiveText(block, dataRef.current.root.id),
      save: (blockId: string) => onSaveTextRef.current(blockId),
      run: async (command: BlockTextCommand) => {
        const focus = await onBlockTextCommandRef.current(command);
        if (focus) editorStore.getState().requestFocus(focus.blockId, focus.offset);
      },
      sendCursor: (blockId: string, cursor: Omit<PeerCursor, "blockId"> | null) => {
        // Moving to another block can end the old editor after the new one started; keep the new cursor.
        if (!cursor && cursorBlockRef.current !== blockId) return;
        cursorBlockRef.current = cursor ? blockId : null;
        presenceRef.current?.sendCursor(cursor ? { blockId, ...cursor } : null);
      },
      searchPeople: (query: string, signal: AbortSignal) =>
        peopleService.search(dataRef.current.workspace.id, dataRef.current.root.id, query, signal),
    }),
    [editorStore],
  );

  // Undo and redo for the whole page. Capturing keeps them from ProseMirror and the browser's own
  // contenteditable undo; plain inputs (cells, dialogs) keep their native undo. With nothing
  // focused, the editor used last takes them, so a page and its peek never both undo.
  React.useEffect(() => {
    if (!editable) return;
    function handleKeyDown(event: KeyboardEvent) {
      const key = event.key.toLowerCase();
      if (!(event.metaKey || event.ctrlKey) || (key !== "z" && key !== "y")) return;
      const target = event.target as HTMLElement | null;
      if (!target || target instanceof HTMLInputElement || target instanceof HTMLTextAreaElement) return;
      const nothingFocused = target === document.body || target === document.documentElement;
      if (!editorRef.current?.contains(target) && !(nothingFocused && lastUsedEditor === editorRef.current)) return;
      event.preventDefault();
      event.stopPropagation();
      void blockText.run({ kind: key === "y" || event.shiftKey ? "redo" : "undo" });
    }
    document.addEventListener("keydown", handleKeyDown, true);
    return () => document.removeEventListener("keydown", handleKeyDown, true);
  }, [editable, blockText]);

  // The same elements until one of these changes, so what renders often (the selection
  // band, other people's cursors) doesn't go through every row of a long page.
  const rows = React.useMemo(
    () =>
      visibleBlocks.slice(0, shownRows).map((row) => (
        <BlockRow
          key={row.id}
          actor={rowData.actor}
          data={rowData}
          pending={interactionDisabled}
          row={row}
          dropPosition={dropTarget?.id === row.id ? dropTarget.position : null}
          {...rowHandlers}
        />
      )),
    [visibleBlocks, shownRows, rowData, interactionDisabled, dropTarget, rowHandlers],
  );

  return (
    <BlockTextContext.Provider value={blockText}>
    <div
      className="editor"
      data-table-page={tableRoot(data.root) ? "true" : undefined}
      data-full-width={data.root.type === "page" && data.root.properties.fullWidth === true ? "true" : undefined}
      ref={editorRef}
      onFocusCapture={() => { lastUsedEditor = editorRef.current; }}
    >
      {lastError && <div className="error">{lastError}</div>}
      {pageDeleted && (
        <div className="error" role="status">
          This page was deleted or moved to a table without pages. Editing is disabled.
        </div>
      )}
      <div className="page-header">
        <PageHeaderIcon
          block={data.root}
          workspaceId={data.workspace.id}
          editable={editable && !contentMissing && !pageDeleted && !interactionDisabled}
          onChange={(icon) => onUpdateProperties(data.root, { ...data.root.properties, icon })}
        />
        <PageTitle block={data.root} editable={editable && !contentMissing && !pageDeleted} />
        <PagePeers peers={peers} />
        <RowProperties data={data} pending={interactionDisabled} />
      </div>

      <div
        className="blocks"
        ref={blocksRef}
        onDragOver={(event) => {
          if (!editable) return;
          const dragged = draggedEditorBlocks(editorStore);
          if (dragged.length === 0) return;

          const target = nearestEditorDropTarget(editorStore, event, visibleBlocks);
          if (!target || !canDropOn(editorStore, target.block, dragged)) return;

          event.preventDefault();
          setDropTarget({ id: target.block.id, position: target.position });
        }}
        onDragLeave={(event) => {
          if (event.currentTarget.contains(event.relatedTarget as Node | null)) return;
          setDropTarget(null);
        }}
        onDrop={(event) => {
          if (!editable) return;
          event.preventDefault();
          const dragged = draggedEditorBlocks(editorStore);
          const target = dropTarget
            ? editorStore.getState().blocksById[dropTarget.id]
            : nearestEditorDropTarget(editorStore, event, visibleBlocks)?.block;
          const position = dropTarget?.position ?? nearestEditorDropTarget(editorStore, event, visibleBlocks)?.position;

          setDropTarget(null);
          editorStore.getState().setDraggedBlocks([]);
          if (dragged.length === 0 || !target || !position || !canDropOn(editorStore, target, dragged)) return;
          editorStore.getState().setSelectedBlocks([]);
          onMoveBlocks(dragged, target, position);
        }}
      >
        {/* A table's page: its views as tabs plus its fields and indexes. */}
        {data.root.type === "table" && <TablePage data={data} pending={interactionDisabled} onEdit={onEdit} />}
        {/* A view opened on its own: one shared with the user. */}
        {data.root.type === "table_view" && (
          <TableViewBlock
            block={data.root}
            data={data}
            pending={interactionDisabled}
            onPropertiesSaved={() => onEdit(() => pageService.loadCachedPage(data.root.id))}
          />
        )}
        {contentMissing && <div className="table-view-empty">Not available offline</div>}
        {!contentMissing && !tableRoot(data.root) && visibleBlocks.length === 0 && (
          <button
            className="empty editor-empty-action"
            type="button"
            disabled={interactionDisabled}
            onClick={() => {
              void onCreateBlock("", "text").then((blockId) => {
                if (blockId) focusBlockInput(editorStore, blockId);
              });
            }}
          >
            Type something
          </button>
        )}
        {!contentMissing && !tableRoot(data.root) && rows}
      </div>
      {selectionBand && createPortal(<div className="block-selection-band" style={selectionBand} />, document.body)}
      {narrow && editable && (
        <PhoneEditToolbar
          editorRef={editorRef}
          pending={interactionDisabled}
          onAddBlock={(blockId) => {
            const block = editorStore.getState().blocksById[blockId];
            if (!block) return;
            void onCreateBlockAfter(block, "", "text").then((created) => {
              if (created) focusBlockInput(editorStore, created);
            });
          }}
          onUndo={(redo) => void blockText.run({ kind: redo ? "redo" : "undo" })}
        />
      )}
    </div>
    </BlockTextContext.Provider>
  );
}

/**
 * On a phone, above the keyboard while a block is being edited: what the hover controls and
 * shortcuts do on a computer.
 */
function PhoneEditToolbar({
  editorRef,
  pending,
  onAddBlock,
  onUndo,
}: {
  editorRef: React.RefObject<HTMLDivElement>;
  pending: boolean;
  onAddBlock: (blockId: string) => void;
  onUndo: (redo: boolean) => void;
}) {
  const focusedBlockId = useEditorStore((state) => state.focusedBlockId);
  const [editing, setEditing] = React.useState(false);

  React.useEffect(() => {
    const changed = () => {
      const active = document.activeElement;
      setEditing(Boolean(active && active !== document.body && editorRef.current?.querySelector(".blocks")?.contains(active)));
    };
    document.addEventListener("focusin", changed);
    document.addEventListener("focusout", changed);
    return () => {
      document.removeEventListener("focusin", changed);
      document.removeEventListener("focusout", changed);
    };
  }, [editorRef]);

  // The browser scrolls the caret just above the keyboard, which leaves it under this bar (or
  // under the page's sticky top bar); scroll it clear of both.
  const toolbarRef = React.useRef<HTMLDivElement>(null);
  React.useEffect(() => {
    if (!editing) return;
    let frame = 0;
    const reveal = () => {
      cancelAnimationFrame(frame);
      frame = requestAnimationFrame(() => {
        const active = document.activeElement as HTMLElement | null;
        const scroller = active?.closest<HTMLElement>(".content-shell");
        const toolbar = toolbarRef.current;
        if (!active || !scroller || !toolbar) return;
        const selection = document.getSelection();
        const range = selection?.rangeCount ? selection.getRangeAt(0) : null;
        let caret = range && active.contains(range.endContainer) ? range.getClientRects()[0] : undefined;
        if (!caret || caret.height === 0) caret = active.getBoundingClientRect();
        const topBar = scroller.querySelector(".content-topbar")?.getBoundingClientRect();
        const top = (topBar?.bottom ?? scroller.getBoundingClientRect().top) + 8;
        const bottom = toolbar.getBoundingClientRect().top - 8;
        if (caret.bottom > bottom) scroller.scrollTop += caret.bottom - bottom;
        else if (caret.top < top) scroller.scrollTop -= top - caret.top;
      });
    };
    reveal();
    window.addEventListener("resize", reveal);
    window.visualViewport?.addEventListener("resize", reveal);
    document.addEventListener("selectionchange", reveal);
    return () => {
      cancelAnimationFrame(frame);
      window.removeEventListener("resize", reveal);
      window.visualViewport?.removeEventListener("resize", reveal);
      document.removeEventListener("selectionchange", reveal);
    };
  }, [editing]);

  if (!editing || !focusedBlockId) return null;

  // Pressed without taking the focus, so the keyboard stays open.
  const control = (label: string, icon: typeof appIcons.plus, action: () => void) => (
    <button
      type="button"
      aria-label={label}
      disabled={pending}
      onPointerDown={(event) => event.preventDefault()}
      onClick={action}
    >
      <AppIcon icon={icon} size={22} />
    </button>
  );

  return (
    <div ref={toolbarRef} className="phone-edit-toolbar" role="toolbar" aria-label="Editing">
      {control("Add block", appIcons.plus, () => onAddBlock(focusedBlockId))}
      {control("Block menu", appIcons.grip, () => {
        (document.activeElement as HTMLElement | null)?.blur();
        editorRef.current?.querySelector<HTMLButtonElement>(`[data-block-row-id="${CSS.escape(focusedBlockId)}"] .handle`)?.click();
      })}
      {control("Undo", appIcons.undo, () => onUndo(false))}
      {control("Redo", appIcons.redo, () => onUndo(true))}
      <span className="phone-edit-toolbar-gap" />
      {control("Hide keyboard", appIcons.keyboardHide, () => (document.activeElement as HTMLElement | null)?.blur())}
    </div>
  );
}

/** Everyone else on the page, one badge per user. */
function PagePeers({ peers }: { peers: PagePeer[] }) {
  const users = [...new Map(peers.map((peer) => [peer.userId, peer])).values()];
  if (users.length === 0) return null;

  return (
    <div className="page-peers" aria-label="On this page">
      {users.map((peer) => (
        <span key={peer.userId} className="page-peer" title={peer.name} style={{ "--peer-color": peerColor(peer.userId) } as React.CSSProperties}>
          {firstGrapheme(peer.name.trim()).toUpperCase() || "?"}
        </span>
      ))}
    </div>
  );
}

/** The page title: block text like any other, so it merges, shows cursors and has undo. */
/** The page's icon above its title, which opens the icon picker; "Add icon" while it has none. */
function PageHeaderIcon({ block, workspaceId, editable, onChange }: {
  block: StoredBlock;
  workspaceId: string;
  editable: boolean;
  onChange(icon: string | null): Promise<void>;
}) {
  const icon = typeof block.properties.icon === "string" ? block.properties.icon : null;
  if (!editable) return icon ? <div className="page-header-icon"><PageIcon value={icon} size={78} flush /></div> : null;
  return <div className="page-header-icon" data-empty={icon ? undefined : ""}>
    <IconPickerPopover
      value={icon}
      label="Page icon"
      onChange={(next) => void onChange(next)}
      onUpload={(file) => uploadIcon(workspaceId, block.id, file)}
      trigger={icon
        ? <TriggerButton className="page-header-icon-button" aria-label="Change icon"><PageIcon value={icon} size={78} flush /></TriggerButton>
        : <TriggerButton className="page-header-add-icon"><AppIcon icon={appIcons.emojiHappy} size={16} /> Add icon</TriggerButton>}
    />
  </div>;
}

/** Uploads an image as the icon of `blockId`; gives the stored icon. */
async function uploadIcon(workspaceId: string, blockId: string, file: File): Promise<string> {
  const asset = await fileService.uploadImage(workspaceId, blockId, file);
  return `file:${asset.id}`;
}

function PageTitle({ block, editable }: { block: StoredBlock; editable: boolean }) {
  const editorStore = useEditorStoreApi();
  const blockText = useBlockText();
  const focusRequest = useEditorStore((state) => (state.focusRequest?.blockId === block.id ? state.focusRequest : null));
  const remoteCursors = useRemoteCursors(block.id);

  return (
    <RichTextEditor
      spans={block.textSpans}
      className="title-input"
      placeholder="Untitled"
      disabled={!editable}
      focusRequest={focusRequest}
      openLiveText={() => blockText.openLiveText(block)}
      onSave={() => void blockText.save(block.id)}
      remoteCursors={remoteCursors}
      onCursor={(cursor) => blockText.sendCursor(block.id, cursor)}
      onSearchPeople={blockText.searchPeople}
      onKeyDown={(event, text) => {
        // Enter or ArrowDown on the last line continues in the first block.
        if (event.key !== "Enter" && !(event.key === "ArrowDown" && text.atEdge("down"))) return false;
        const first = editorStore.getState().visibleBlocks[0];
        if (first) focusBlockInput(editorStore, first.id, 0);
        return true;
      }}
    />
  );
}

/** Other users' cursors in a block's text, coloured per user. */
function useRemoteCursors(blockId: string): RemoteCursor[] {
  const peers = useEditorStore((state) => state.peersByBlock[blockId] ?? NO_PEERS);
  return React.useMemo(
    () =>
      peers.map((peer) => ({ presenceId: peer.presenceId, name: peer.name, color: peerColor(peer.userId), anchor: peer.anchor, head: peer.head })),
    [peers],
  );
}

const BlockRow = React.memo(function BlockRow({
  actor,
  data,
  pending,
  row,
  dropPosition,
  onChangeType,
  onCreateBlockAfter,
  onDeleteBlock,
  onDeleteBlocks,
  onToggleTodo,
  onUpdateProperties,
}: {
  actor: StoredActor;
  data: LocalSnapshot;
  pending: boolean;
  row: VisibleBlock;
  dropPosition: "before" | "after" | null;
  onChangeType: (block: StoredBlock, type: BlockType) => void;
  onCreateBlockAfter: (block: StoredBlock, text: string, type: BlockType) => Promise<string | null>;
  onDeleteBlock: (block: StoredBlock) => Promise<void>;
  onDeleteBlocks: (blocks: StoredBlock[]) => Promise<void>;
  onToggleTodo: (block: StoredBlock) => void;
  onUpdateProperties: (block: StoredBlock, properties: Record<string, unknown>) => Promise<void>;
}) {
  const editorStore = useEditorStoreApi();
  const block = useEditorStore((state) => state.blocksById[row.id]);
  const collapsed = useEditorStore((state) => state.collapsedBlockIds[row.id] === true);
  const focused = useEditorStore((state) => state.focusedBlockId === row.id);
  const selected = useEditorStore((state) => state.selectedBlockIds[row.id] === true);
  const listNumber = useEditorStore((state) =>
    state.blocksById[row.id]?.type === "numbered_list" ? numberedListPosition(state.visibleBlocks, state.blocksById, row.id) : 0,
  );
  const setFocusedBlock = useEditorStore((state) => state.setFocusedBlock);
  const toggleCollapsed = useEditorStore((state) => state.toggleCollapsed);
  const [handleMenuOpen, setHandleMenuOpen] = React.useState(false);
  /** What the open menu acts on: the selection when this block is in it, else this block. */
  const [menuBlocks, setMenuBlocks] = React.useState<StoredBlock[]>([]);
  const [imageEditor, setImageEditor] = React.useState<ImageEditor>(null);
  const [embedEditor, setEmbedEditor] = React.useState<EmbedEditor>(null);
  const [appEmbedEditor, setAppEmbedEditor] = React.useState<AppEmbedEditor>(null);
  const storedWideWidth =
    (block?.type === "embed" || block?.type === "image") && typeof block.properties.width === "number"
      ? block.properties.width
      : null;
  const [liveBlockWidth, setLiveBlockWidth] = React.useState<number | null | undefined>(undefined);
  React.useEffect(() => {
    setLiveBlockWidth(undefined);
  }, [storedWideWidth]);
  const effectiveBlockWidth = liveBlockWidth !== undefined ? liveBlockWidth : storedWideWidth;
  const wideBlockWidth = effectiveBlockWidth !== null && effectiveBlockWidth > 100 ? effectiveBlockWidth : null;
  const handleRef = React.useRef<HTMLButtonElement>(null);
  const rowRef = React.useRef<HTMLDivElement>(null);
  // Most rows of a long page are never scrolled to: their controls wait until they come near. They
  // stay from then on, as a dragged handle has to outlive scrolling away from its row.
  const seen = useSeen(rowRef);
  if (!block) return null;

  return (
    <div
      ref={rowRef}
      className="block-row"
      data-block-row-id={block.id}
      data-drop-position={dropPosition ?? undefined}
      data-focused={focused}
      data-selected={selected || undefined}
      data-type={block.type}
      data-wide={wideBlockWidth !== null || undefined}
      style={{
        "--block-depth": row.depth,
        ...(wideBlockWidth !== null ? { "--wide-block-width": `${wideBlockWidth}%` } : {}),
      } as React.CSSProperties}
    >
      <BlockAgentMarker pageId={data.root.id} blockId={block.id} />
      {(seen || focused) && <div className="block-leading-actions">
        <button
          className="block-add-button"
          type="button"
          disabled={pending}
          aria-label="Add block"
          onClick={() => {
            void onCreateBlockAfter(block, "", "text").then((blockId) => {
              if (blockId) focusBlockInput(editorStore, blockId);
            });
          }}
        >
          <AppIcon icon={appIcons.plus} size={20} />
        </button>
        <BlockHandle
          block={block}
          collapsed={collapsed}
          handleRef={handleRef}
          hasChildren={row.hasChildren}
          menuOpen={handleMenuOpen}
          pending={pending}
          onOpenMenu={(shift) => {
            if (shift) {
              toggleSelected(editorStore, block.id);
              return;
            }
            setMenuBlocks(selected ? selectedTopBlocks(editorStore) : [block]);
            setHandleMenuOpen((value) => !value);
          }}
          onEndDrag={() => editorStore.getState().setDraggedBlocks([])}
          onStartDrag={() => {
            lastUsedEditor = handleRef.current?.closest<HTMLDivElement>(".editor") ?? lastUsedEditor;
            const state = editorStore.getState();
            // A selected block's handle drags the whole selection; another one drags only itself.
            if (state.selectedBlockIds[block.id]) {
              state.setDraggedBlocks(selectedTopBlocks(editorStore).map((selected) => selected.id));
            } else {
              state.setSelectedBlocks([]);
              state.setDraggedBlocks([block.id]);
            }
          }}
          onToggleCollapsed={() => toggleCollapsed(block.id)}
        />
      </div>}

      {handleMenuOpen && (
        <BlockInfoMenu
          actor={actor}
          block={block}
          data={data}
          anchor={handleRef}
          pending={pending}
          count={menuBlocks.length}
          onClose={() => setHandleMenuOpen(false)}
          onChangeType={(type) => {
            for (const target of menuBlocks) onChangeType(target, type);
            editorStore.getState().setSelectedBlocks([]);
          }}
          onDelete={() => {
            editorStore.getState().setSelectedBlocks([]);
            return menuBlocks.length > 1 ? onDeleteBlocks(menuBlocks) : onDeleteBlock(block);
          }}
          onEditImage={setImageEditor}
          onEditEmbed={setEmbedEditor}
          onEditAppEmbed={setAppEmbedEditor}
          onUpdateProperties={(properties) => onUpdateProperties(block, properties)}
        />
      )}

      <BlockRenderer
        block={block}
        data={data}
        listNumber={listNumber}
        pending={pending}
        onChangeType={onChangeType}
        onDeleteBlock={onDeleteBlock}
        onFocus={() => setFocusedBlock(block.id)}
        imageEditor={imageEditor}
        onCloseImageEditor={() => setImageEditor(null)}
        onEditAltText={() => setImageEditor("alt")}
        embedEditor={embedEditor}
        onCloseEmbedEditor={() => setEmbedEditor(null)}
        appEmbedEditor={appEmbedEditor}
        onCloseAppEmbedEditor={() => setAppEmbedEditor(null)}
        onLiveWidthChange={setLiveBlockWidth}
        onToggleTodo={() => onToggleTodo(block)}
        onUpdateProperties={(properties) => onUpdateProperties(block, properties)}
      />
    </div>
  );
});

function RowProperties({ data, pending }: { data: LocalSnapshot; pending: boolean }) {
  const access = useAppStore((state) => state.authorization.access);
  const [table, setTable] = React.useState<TableSyncResponse | null>(null);
  const [relatedTables, setRelatedTables] = React.useState<Record<string, TableSyncResponse>>({});
  const [error, setError] = React.useState<string | null>(null);

  const reload = React.useCallback(async () => {
    if (data.root.alive === false) {
      setTable(null);
      return;
    }
    try {
      setError(null);
      setTable(await tableService.syncRowProperties(data.root.id, data.root.parentId));
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Failed to load properties");
    }
  }, [data.root.id, data.root.parentId, data.root.alive]);

  React.useEffect(() => {
    void reload();
  }, [reload]);

  // What couldn't load offline loads once the connection is back.
  const online = useAppStore((state) => state.sync.connection === "online");
  React.useEffect(() => {
    if (online && error) void reload();
  }, [online, reload]);

  React.useEffect(() => {
    function handleTableChanged(event: Event) {
      const detail = (event as CustomEvent<{ tableId?: string; rowIds?: string[] }>).detail;
      if (detail?.tableId === table?.tableId || (Array.isArray(detail?.rowIds) && detail.rowIds.includes(data.root.id))) {
        void reload();
      }
    }

    window.addEventListener("table_changed", handleTableChanged);
    return () => window.removeEventListener("table_changed", handleTableChanged);
  }, [reload, table?.tableId, data.root.id]);

  React.useEffect(() => {
    const availableTableIds = new Set((table?.availableTables ?? []).map((item) => item.id));
    const targetIds = Array.from(new Set(
      (table?.fields ?? [])
        .filter((field) =>
          field.type === "relation" &&
          typeof field.config.targetTableId === "string" &&
          availableTableIds.has(field.config.targetTableId)
        )
        .map((field) => String(field.config.targetTableId)),
    ));
    const missing = targetIds.filter((id) => !relatedTables[id]);
    if (missing.length === 0) return;

    let active = true;
    void Promise.all(missing.map(async (id) => [id, await tableService.syncTable(id)] as const))
      .then((items) => {
        if (active) setRelatedTables((current) => ({ ...current, ...Object.fromEntries(items) }));
      })
      .catch((reason) => {
        if (active) setError(reason instanceof Error ? reason.message : "Failed to load relation options");
      });
    return () => { active = false; };
  }, [relatedTables, table]);

  if (!table) return error ? <div className="row-properties-error" role="alert">{error}</div> : null;

  const row = table.rows.find((candidate) => candidate.id === data.root.id);
  if (!row) return <div className="row-properties-error" role="alert">Row properties are incomplete</div>;

  const fields = table.fields.filter((field) => field.type !== "title" && field.defaultVisible);
  const values = new Map(table.values.map((value) => [`${value.rowId}:${value.fieldId}`, value]));
  if (fields.length === 0) return error ? <div className="row-properties-error" role="alert">{error}</div> : null;

  async function runMutation(mutation: () => Promise<void>): Promise<boolean> {
    try {
      setError(null);
      await mutation();
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Failed to update property");
      return false;
    }
    await reload();
    return true;
  }

  return (
    <section className="row-properties" aria-label="Page properties">
      {fields.map((field) => (
        <div className="row-property" key={field.id}>
          <span className="row-property-name" title={field.name}>
            <AppIcon icon={tablePropertyIcon(field.type)} size={16} />
            <span>{field.name}</span>
          </span>
          <div className="row-property-value">
            <TableCell
              actors={table.actors}
              people={table.people ?? []}
              data={data}
              field={field}
              canEditSchema={hasCapability(access.resources[table.tableId], "edit_content")}
              pending={pending}
              relatedTable={relatedTableForField(field, table.fields, relatedTables)}
              rowId={row.id}
              value={values.get(`${row.id}:${field.id}`)}
              focusRequested={false}
              onFocusConsumed={() => {}}
              onTitleEnter={() => Promise.resolve(false)}
              onMutate={runMutation}
            />
          </div>
        </div>
      ))}
      {table.taskSource?.parentField && (
        <TaskSubtasksSection
          data={data}
          rowId={row.id}
          taskSource={table.taskSource}
          canEdit={!pending && hasCapability(access.resources[table.tableId], "edit_content")}
          onChanged={() => void reload()}
        />
      )}
      {error && <div className="row-properties-error" role="alert">{error}</div>}
    </section>
  );
}

function BlockHandle({
  block,
  collapsed,
  handleRef,
  hasChildren,
  menuOpen,
  pending,
  onOpenMenu,
  onEndDrag,
  onStartDrag,
  onToggleCollapsed,
}: {
  block: StoredBlock;
  collapsed: boolean;
  handleRef: React.RefObject<HTMLButtonElement>;
  hasChildren: boolean;
  menuOpen: boolean;
  pending: boolean;
  /** `shift`: Shift was held, which adds the block to the selection or takes it out. */
  onOpenMenu: (shift: boolean) => void;
  onEndDrag: () => void;
  onStartDrag: () => void;
  onToggleCollapsed: () => void;
}) {
  return (
    <div className="block-handle-cell">
      {hasChildren && (
        <button className="collapse-button" type="button" disabled={pending} onClick={onToggleCollapsed}>
          <AppIcon icon={collapsed ? appIcons.chevronRight : appIcons.chevronDown} size={15} />
        </button>
      )}
      <button
        ref={handleRef}
        className="handle"
        data-open={menuOpen}
        aria-expanded={menuOpen}
        type="button"
        disabled={pending}
        aria-label="Block menu"
        draggable
        onClick={(event) => {
          event.stopPropagation();
          onOpenMenu(event.shiftKey);
        }}
        onDragStart={(event) => {
          onStartDrag();
          event.dataTransfer.effectAllowed = "move";
          event.dataTransfer.setData("text/plain", block.id);
        }}
        onDragEnd={onEndDrag}
      >
        <AppIcon icon={appIcons.grip} size={20} />
      </button>
    </div>
  );
}

/** What the image block edits in place, opened from the block menu. */
type ImageEditor = "caption" | "alt" | "file" | null;

/** The block handle's menu: convert, the image's settings, actions, with a search over them. */
function BlockInfoMenu({
  actor,
  anchor,
  block,
  count,
  data,
  pending,
  onClose,
  onChangeType,
  onDelete,
  onEditImage,
  onEditEmbed,
  onEditAppEmbed,
  onUpdateProperties,
}: {
  actor: StoredActor;
  anchor: React.RefObject<HTMLButtonElement>;
  block: StoredBlock;
  /** How many blocks it acts on: more than one for a selection. */
  count: number;
  data: LocalSnapshot;
  pending: boolean;
  onClose: () => void;
  onChangeType: (type: BlockType) => void;
  onDelete: () => Promise<void>;
  onEditImage: (editor: ImageEditor) => void;
  onEditEmbed: (editor: EmbedEditor) => void;
  onEditAppEmbed: (editor: AppEmbedEditor) => void;
  onUpdateProperties: (properties: Record<string, unknown>) => Promise<void>;
}) {
  const [query, setQuery] = React.useState("");
  const openPage = usePageOpening((state) => state.openPage);
  const access = useAppStore((state) => state.authorization.access);
  // On a phone the keyboard would cover the menu.
  const narrow = useNarrow();
  const act = (action: () => void) => () => {
    action();
    onClose();
  };
  const several = count > 1;
  const imageFolder: BlockMenuFolder[] = block.type === "image" && !several ? [imageMenuFolder(block, pending, onEditImage, onUpdateProperties)] : [];
  const embedFolder: BlockMenuFolder[] = block.type === "embed" && !several ? [embedMenuFolder(block, pending, onEditEmbed, onUpdateProperties)] : [];
  const appEmbedFolder: BlockMenuFolder[] =
    block.type === "app_embed" && !several ? [appEmbedMenuFolder(block, access.resources, pending, onEditAppEmbed, openPage)] : [];
  const menuFolders: BlockMenuFolder[] = [
    ...imageFolder,
    ...embedFolder,
    ...appEmbedFolder,
    {
      id: "convert",
      label: "Convert into",
      icon: appIcons.edit,
      items: blockOptions.map((option) => ({
        id: option.type,
        label: option.label,
        icon: option.icon,
        active: !several && option.type === block.type,
        onSelect: () => onChangeType(option.type),
      })),
    },
  ];
  const hasAgents = useAgentStore((state) => state.agents.length > 0);
  const actionItems: BlockMenuItem[] = [
    ...(hasAgents && !several
      ? [{
          id: "ask-agent",
          label: "Ask agent",
          icon: appIcons.robot,
          onSelect: () => useAgentStore.getState().pointAt(data.root.id, block.id),
        }]
      : []),
    {
      id: "delete",
      label: several ? `Delete ${count} blocks` : "Delete",
      icon: appIcons.trash,
      danger: true,
      disabled: pending,
      onSelect: () => void onDelete(),
    },
  ];
  const searchActive = query.trim().length > 0;
  const folders = filteredMenuFolders(query, [
    ...menuFolders,
    { id: "actions", label: "Actions", items: actionItems },
  ]);
  const item = (entry: BlockMenuItem) => <MenuItem
    key={entry.id}
    id={entry.id}
    textValue={entry.label}
    className={[entry.active ? "is-active" : "", entry.danger ? "is-danger" : ""].filter(Boolean).join(" ") || undefined}
    isDisabled={entry.disabled}
    onAction={act(entry.onSelect)}
  >
    {entry.icon ? <AppIcon icon={entry.icon} /> : <span />}
    <span>{entry.label}</span>
  </MenuItem>;

  return (
    <AnchoredPanel anchor={anchor} className="block-info-menu" aria-label="Block menu" onClose={onClose}>
      <Autocomplete inputValue={query} onInputChange={setQuery}>
        <SearchField aria-label="Search the block menu" autoFocus={!narrow} className="block-menu-search-field">
          <Input className="block-menu-search" placeholder="Search" />
        </SearchField>
        <AriaMenu className="overlay-menu-list" aria-label="Block actions" renderEmptyState={() => <div className="block-menu-empty">No results</div>}>
          {searchActive
            ? folders.map((folder) => <MenuGroup key={folder.id} title={folder.label}>{folder.items.map(item)}</MenuGroup>)
            : <>
                {menuFolders.map((folder) => <Submenu key={folder.id} label={folder.label} icon={folder.icon && <AppIcon icon={folder.icon} />}>
                  {folder.items.map(item)}
                </Submenu>)}
                {actionItems.map(item)}
              </>}
        </AriaMenu>
      </Autocomplete>
      {!several && <div className="block-info-text">
        Last edited by <strong>{editorName(block, actor)}</strong>
        <br />
        {formatEditedAt(block.updatedAt)}
      </div>}
    </AnchoredPanel>
  );
}

/** The image block's settings in the block menu; it chooses the file and edits the texts itself. */
function imageMenuFolder(
  block: StoredBlock,
  pending: boolean,
  onEditImage: (editor: ImageEditor) => void,
  onUpdateProperties: (properties: Record<string, unknown>) => Promise<void>,
): BlockMenuFolder {
  const hasFile = typeof block.properties.fileAssetId === "string";
  const caption = String(block.properties.caption ?? "").trim();
  const altText = String(block.properties.altText ?? "").trim();
  const hasWidth = typeof block.properties.width === "number";
  return {
    id: "image",
    label: "Image",
    icon: appIcons.image,
    items: [
      { id: "image-file", label: hasFile ? "Replace image" : "Choose image", icon: appIcons.upload, disabled: pending, onSelect: () => onEditImage("file") },
      {
        id: "image-caption",
        label: caption ? "Remove caption" : "Add caption",
        icon: appIcons.text,
        disabled: pending,
        onSelect: () => (caption ? void onUpdateProperties(imageProperties(block, { caption: "" })) : onEditImage("caption")),
      },
      { id: "image-alt", label: altText ? "Edit alt text" : "Add alt text", icon: appIcons.edit, disabled: pending, onSelect: () => onEditImage("alt") },
      ...(hasWidth
        ? [{
            id: "image-reset-size",
            label: "Reset size",
            icon: appIcons.expand,
            disabled: pending,
            onSelect: () => void onUpdateProperties(imageProperties(block, { width: null })),
          }]
        : []),
    ],
  };
}

/** The embed block's settings in the block menu: edit link, open original, caption, and reset size. */
function embedMenuFolder(
  block: StoredBlock,
  pending: boolean,
  onEditEmbed: (editor: EmbedEditor) => void,
  onUpdateProperties: (properties: Record<string, unknown>) => Promise<void>,
): BlockMenuFolder {
  const url = typeof block.properties.url === "string" ? block.properties.url : "";
  const resolved = url ? resolveEmbedUrl(url) : null;
  const height = typeof block.properties.height === "number" ? block.properties.height : null;
  const width = typeof block.properties.width === "number" ? block.properties.width : null;
  const caption = String(block.properties.caption ?? "").trim();
  return {
    id: "embed",
    label: "Embed",
    icon: appIcons.externalLink,
    items: [
      { id: "embed-url", label: url ? "Edit link" : "Add link", icon: appIcons.link, disabled: pending, onSelect: () => onEditEmbed("url") },
      ...(resolved && !resolved.error
        ? [{
            id: "embed-open",
            label: "Open original",
            icon: appIcons.externalLink,
            onSelect: () => window.open(resolved.originalUrl, "_blank", "noopener,noreferrer"),
          }]
        : []),
      ...(url
        ? [{
            id: "embed-caption",
            label: caption ? "Remove caption" : "Add caption",
            icon: appIcons.text,
            disabled: pending,
            onSelect: () => (caption ? void onUpdateProperties({ url, height, width, caption: "" }) : onEditEmbed("caption")),
          }]
        : []),
      ...(url && (width !== null || height !== null)
        ? [{
            id: "embed-reset-size",
            label: "Reset size",
            icon: appIcons.expand,
            disabled: pending,
            onSelect: () => void onUpdateProperties({ url, height: null, width: null, caption }),
          }]
        : []),
    ],
  };
}

/** The embedded app block's settings in the block menu: change app/entry and open app (when accessible). */
function appEmbedMenuFolder(
  block: StoredBlock,
  resources: Record<string, string>,
  pending: boolean,
  onEditAppEmbed: (editor: AppEmbedEditor) => void,
  openPage: (pageId: string, mode?: "full" | "side" | "center") => void,
): BlockMenuFolder {
  const appId = typeof block.properties.appId === "string" ? block.properties.appId : null;
  const canOpenApp = Boolean(appId && hasCapability(resources[appId], "view"));
  return {
    id: "app_embed",
    label: "App",
    icon: appIcons.window,
    items: [
      { id: "app-embed-pick", label: appId ? "Change app" : "Choose app", icon: appIcons.window, disabled: pending, onSelect: () => onEditAppEmbed("picker") },
      ...(canOpenApp && appId
        ? [{
            id: "app-embed-open",
            label: "Open app",
            icon: appIcons.externalLink,
            onSelect: () => openPage(appId, "full"),
          }]
        : []),
    ],
  };
}

function BlockRenderer({
  block,
  data,
  listNumber,
  imageEditor,
  embedEditor,
  appEmbedEditor,
  pending,
  onChangeType,
  onDeleteBlock,
  onCloseImageEditor,
  onEditAltText,
  onCloseEmbedEditor,
  onCloseAppEmbedEditor,
  onLiveWidthChange,
  onFocus,
  onToggleTodo,
  onUpdateProperties,
}: {
  block: StoredBlock;
  data: LocalSnapshot;
  listNumber: number;
  imageEditor: ImageEditor;
  embedEditor: EmbedEditor;
  appEmbedEditor: AppEmbedEditor;
  pending: boolean;
  onChangeType: (block: StoredBlock, type: BlockType) => void;
  onDeleteBlock: (block: StoredBlock) => Promise<void>;
  onCloseImageEditor: () => void;
  onEditAltText: () => void;
  onCloseEmbedEditor: () => void;
  onCloseAppEmbedEditor: () => void;
  onLiveWidthChange?: (width: number | null) => void;
  onFocus: () => void;
  onToggleTodo: () => void;
  onUpdateProperties: (properties: Record<string, unknown>) => Promise<void>;
}) {
  switch (block.type) {
    case "divider":
      return <div className="divider-block" />;
    case "code":
      return <BlockTitleEditor block={block} className="code" pending={pending} onChangeType={onChangeType} onDeleteBlock={onDeleteBlock} onFocus={onFocus} />;
    case "quote":
      return <BlockTitleEditor block={block} className="quote" pending={pending} onChangeType={onChangeType} onDeleteBlock={onDeleteBlock} onFocus={onFocus} />;
    case "callout":
      return <CalloutBlock block={block} pending={pending} onChangeType={onChangeType} onDeleteBlock={onDeleteBlock} onFocus={onFocus} onUpdateProperties={onUpdateProperties} />;
    case "heading_1":
    case "heading_2":
    case "heading_3":
    case "heading_4":
      return <BlockTitleEditor block={block} className={block.type} pending={pending} onChangeType={onChangeType} onDeleteBlock={onDeleteBlock} onFocus={onFocus} />;
    case "bullet_list":
      return <ListBlock marker="•" block={block} pending={pending} onChangeType={onChangeType} onDeleteBlock={onDeleteBlock} onFocus={onFocus} />;
    case "numbered_list":
      return <ListBlock marker={`${listNumber}.`} block={block} pending={pending} onChangeType={onChangeType} onDeleteBlock={onDeleteBlock} onFocus={onFocus} />;
    case "todo":
      return <TodoBlock block={block} pending={pending} onChangeType={onChangeType} onDeleteBlock={onDeleteBlock} onFocus={onFocus} onToggleTodo={onToggleTodo} />;
    case "table_view":
      // Views live in their table, which shows them as tabs (`TablePage`).
      return null;
    case "database_view":
      return <DatabaseViewBlock block={block} data={data} pending={pending} onDeleteBlock={onDeleteBlock} onUpdateProperties={onUpdateProperties} />;
    case "html":
      return <HtmlBlock block={block} pageId={data.root.id} pending={pending} onUpdateProperties={onUpdateProperties} />;
    case "embed":
      return <EmbedBlock block={block} pageId={data.root.id} editor={embedEditor} pending={pending} onCloseEditor={onCloseEmbedEditor} onLiveWidthChange={onLiveWidthChange} onUpdateProperties={onUpdateProperties} />;
    case "app_embed":
      return <AppEmbed block={block} pageId={data.root.id} editor={appEmbedEditor} pending={pending} onCloseEditor={onCloseAppEmbedEditor} onUpdateProperties={onUpdateProperties} />;
    case "image":
      return <ImageBlock block={block} pageId={data.root.id} workspaceId={data.workspace.id} editor={imageEditor} pending={pending} onCloseEditor={onCloseImageEditor} onEditAltText={onEditAltText} onLiveWidthChange={onLiveWidthChange} onUpdateProperties={onUpdateProperties} />;
    case "file":
      return <FileBlock block={block} pageId={data.root.id} workspaceId={data.workspace.id} pending={pending} onUpdateProperties={onUpdateProperties} />;
    case "text":
      return <BlockTitleEditor block={block} pending={pending} onChangeType={onChangeType} onDeleteBlock={onDeleteBlock} onFocus={onFocus} />;
    case "page":
    case "table":
    case "conversation":
    case "agent":
    case "app":
      return <ChildPageBlock block={block} />;
  }
}

/** Pages that are a table or a standalone view instead of rich-text blocks. */
function tableRoot(root: StoredBlock): boolean {
  return root.type === "table" || root.type === "table_view";
}

/** Fields an index can hold, and those it can hold descending (`Backend.Tables.RowIndexes`). */
const indexFieldTypes = new Set(["title", "text", "boolean", "select", "status", "person", "file", "multi_select", "relation", "created_by", "number", "unique_id", "datetime", "created_time", "last_edited_time"]);
const indexInvertibleTypes = new Set(["number", "unique_id", "datetime", "created_time", "last_edited_time", "boolean"]);

/**
 * A table's page: its views as tabs, Notion-style inline property editing in the grid,
 * a centered Indexes modal, and a compact table actions menu.
 */
function TablePage({ data, pending, onEdit }: {
  data: LocalSnapshot;
  pending: boolean;
  onEdit: (edit: () => Promise<LocalSnapshot | null>) => Promise<void>;
}) {
  const table = data.root;
  const access = useAppStore((state) => state.authorization.access);
  const blocks = React.useMemo(() => new Map(data.blocks.map((block) => [block.id, block])), [data.blocks]);
  const views = data.root.children
    .map((id) => blocks.get(id))
    .filter((block): block is StoredBlock => Boolean(block?.alive && block.type === "table_view"));
  const canEditTable = hasCapability(access.resources[table.id], "edit_content");
  const canManageResource = hasCapability(access.resources[table.id], "manage_resource");
  const [selectedId, setSelectedId] = React.useState<string | null>(() => viewIdFromSearch(window.location.search));
  const [settingsRequest, setSettingsRequest] = React.useState(0);

  React.useEffect(() => {
    setSelectedId(viewIdFromSearch(window.location.search));
  }, [table.id]);

  React.useEffect(() => {
    function handlePopState() {
      setSelectedId(viewIdFromSearch(window.location.search));
    }
    window.addEventListener("popstate", handlePopState);
    return () => window.removeEventListener("popstate", handlePopState);
  }, []);

  const selectView = React.useCallback((nextViewId: string | null) => {
    setSelectedId(nextViewId);
    const url = new URL(window.location.href);
    if (nextViewId) url.searchParams.set("view", nextViewId);
    else url.searchParams.delete("view");
    window.history.replaceState(window.history.state, "", `${url.pathname}${url.search}${url.hash}`);
  }, []);
  const viewMoreAnchorRef = React.useRef<HTMLButtonElement>(null);
  const [barActionsSlot, setBarActionsSlot] = React.useState<HTMLDivElement | null>(null);
  const [indexesModalOpen, setIndexesModalOpen] = React.useState(false);
  const [taskTable, setTaskTable] = React.useState<TableSyncResponse | null>(null);
  const [appOwned, setAppOwned] = React.useState(false);
  const [pagesEnabled, setPagesEnabled] = React.useState(table.properties.pagesEnabled !== false);
  const [togglingPages, setTogglingPages] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  React.useEffect(() => {
    setPagesEnabled(table.properties.pagesEnabled !== false);
  }, [table.id, table.properties.pagesEnabled]);

  React.useEffect(() => {
    let active = true;
    if (!table.parentId) {
      setAppOwned(false);
      return;
    }
    pageService.loadCachedPage(table.parentId)
      .then((parent) => { if (active) setAppOwned(parent?.root.type === "app"); })
      .catch(() => { if (active) setAppOwned(false); });
    return () => { active = false; };
  }, [table.parentId]);

  const currentView = views.find((view) => view.id === selectedId) ?? views[0] ?? null;

  async function edit(change: () => Promise<LocalSnapshot | null>): Promise<void> {
    try {
      setError(null);
      await onEdit(change);
    } catch (reason) {
      setError(errorMessage(reason));
    }
  }

  const viewTabIcon = (raw: unknown) => {
    switch (normalizeViewType(raw)) {
      case "board": return appIcons.columns;
      case "list": return appIcons.listBox;
      case "calendar": return appIcons.calendar;
      case "gallery": return appIcons.image;
      case "timeline": return appIcons.clock;
      case "html": return appIcons.code;
      default: return appIcons.table;
    }
  };

  async function addView(viewType: TableViewType = "grid"): Promise<void> {
    let created: string | null = null;
    await edit(async () => {
      const names: Record<TableViewType, string> = {
        grid: "Table",
        board: "Board",
        list: "List",
        calendar: "Calendar",
        gallery: "Gallery",
        timeline: "Timeline",
        html: "HTML",
      };
      const base = names[viewType];
      const existing = views.filter((v) => normalizeViewType(v.properties.viewType) === viewType).length;
      const label = existing === 0 ? base : `${base} ${existing + 1}`;
      const result = await pageService.createView(data, table.id, label, {
        viewType,
        ...(viewType === "html" ? { html: DEFAULT_HTML_TABLE_VIEW } : {}),
      });
      created = result.pageId;
      return result.snapshot;
    });
    if (created) selectView(created);
  }

  async function openTaskListDialog(): Promise<void> {
    try {
      setError(null);
      setTaskTable(await tableService.syncTable(table.id, undefined, 1));
    } catch (reason) {
      setError(errorMessage(reason));
    }
  }

  async function toggleRowPages(): Promise<void> {
    if (togglingPages) return;
    try {
      setError(null);
      setTogglingPages(true);
      const nextEnabled = !pagesEnabled;
      if (!nextEnabled) {
        const structure = await tableService.tableStructure(data.workspace.id, table.id);
        const pageCount = structure.table.rowPages?.pageCount ?? 0;
        const contentCount = structure.table.rowPages?.pagesWithContentCount ?? 0;
        const tableName = table.text || "Untitled table";
        const detail = contentCount > 0
          ? `This will permanently delete ${pageCount} row page${pageCount === 1 ? "" : "s"} (${contentCount} with page content or custom permissions). Row properties will be kept.`
          : pageCount > 0
            ? `This will permanently delete ${pageCount} empty row page${pageCount === 1 ? "" : "s"}. Row properties will be kept.`
            : "New rows will no longer create backing pages, and opening a row will show its properties.";
        if (!window.confirm(`Disable row pages for "${tableName}"? ${detail}`)) return;
      }
      await tableService.setPagesEnabled(data.workspace.id, table.id, nextEnabled);
      setPagesEnabled(nextEnabled);
      window.dispatchEvent(new CustomEvent("table_changed", { detail: { tableId: table.id } }));
      await edit(() => pageService.loadCachedPage(data.root.id));
    } catch (reason) {
      setError(errorMessage(reason));
    } finally {
      setTogglingPages(false);
    }
  }

  return (
    <div className="database-views">
      <div className="database-bar">
        <div className="database-view-tabs" role="tablist">
          {views.map((view) => (
            <div key={view.id} className="database-view-tab" aria-selected={view.id === currentView?.id}>
              <button
                type="button"
                role="tab"
                aria-selected={view.id === currentView?.id}
                onClick={() => selectView(view.id)}
              >
                <AppIcon icon={viewTabIcon(view.properties.viewType)} size={13} />
                <span>{view.text || "Untitled view"}</span>
              </button>
              {view.id === currentView?.id && canEditTable && (
                <button
                  ref={viewMoreAnchorRef}
                  type="button"
                  className="database-view-tab-more"
                  aria-label="View settings"
                  title="View settings"
                  onClick={() => setSettingsRequest((count) => count + 1)}
                >
                  <AppIcon icon={appIcons.more} size={14} />
                </button>
              )}
            </div>
          ))}
          {canEditTable && (
            <div className="database-view-add">
              <Menu
                aria-label="Add view"
                trigger={
                  <TriggerButton isDisabled={pending} aria-label="Add a view">
                    <AppIcon icon={appIcons.plus} size={14} />
                    <span>View</span>
                  </TriggerButton>
                }
              >
                <MenuItem onAction={() => void addView("grid")}>
                  <AppIcon icon={appIcons.table} />
                  <span>Table</span>
                </MenuItem>
                <MenuItem onAction={() => void addView("board")}>
                  <AppIcon icon={appIcons.columns} />
                  <span>Board</span>
                </MenuItem>
                <MenuItem onAction={() => void addView("list")}>
                  <AppIcon icon={appIcons.listBox} />
                  <span>List</span>
                </MenuItem>
                <MenuItem onAction={() => void addView("calendar")}>
                  <AppIcon icon={appIcons.calendar} />
                  <span>Calendar</span>
                </MenuItem>
                <MenuItem onAction={() => void addView("gallery")}>
                  <AppIcon icon={appIcons.image} />
                  <span>Gallery</span>
                </MenuItem>
                <MenuItem onAction={() => void addView("timeline")}>
                  <AppIcon icon={appIcons.clock} />
                  <span>Timeline</span>
                </MenuItem>
                <MenuItem onAction={() => void addView("html")}>
                  <AppIcon icon={appIcons.code} />
                  <span>HTML view</span>
                </MenuItem>
              </Menu>
            </div>
          )}
        </div>
        <div className="database-bar-right">
          <div ref={setBarActionsSlot} className="database-bar-query-slot" />
          {(appOwned || canEditTable) && (
            <div className="table-bar-actions">
              {appOwned && (
                <span className="table-bar-app-badge" title="Schema and indexes are managed by its app's code">
                  <AppIcon icon={appIcons.lock} size={12} />
                  <span>App schema</span>
                </span>
              )}
              {canEditTable && (
                <button
                  type="button"
                  className="table-bar-button"
                  disabled={pending}
                  onClick={() => setIndexesModalOpen(true)}
                >
                  <AppIcon icon={appIcons.analytics} size={14} />
                  <span>Indexes</span>
                </button>
              )}
              {canEditTable && (
                <Menu
                  aria-label="Table actions"
                  trigger={
                    <TriggerButton className="table-bar-settings" aria-label="Table actions">
                      <AppIcon icon={appIcons.more} size={16} />
                    </TriggerButton>
                  }
                >
                  {canManageResource && (
                    <>
                      <MenuItem isDisabled={togglingPages} onAction={() => void toggleRowPages()}>
                        <AppIcon icon={appIcons.page} />
                        {pagesEnabled ? "Disable row pages…" : "Enable row pages"}
                      </MenuItem>
                      {!appOwned && (
                        <MenuItem onAction={() => void openTaskListDialog()}>
                          <AppIcon icon={appIcons.checkboxList} />
                          Use as task list…
                        </MenuItem>
                      )}
                      <MenuSeparator />
                    </>
                  )}
                  <MenuItem
                    className="is-danger"
                    onAction={() => {
                      if (!window.confirm(`Delete the table "${table.text || "Untitled table"}" with its rows, its ${views.length} view${views.length === 1 ? "" : "s"} and its indexes?`)) return;
                      void onEdit(() => pageService.deletePage(data, data.root, null));
                    }}
                  >
                    <AppIcon icon={appIcons.trash} />
                    Delete table
                  </MenuItem>
                </Menu>
              )}
            </div>
          )}
        </div>
      </div>
      {error && <div className="table-view-empty">{error}</div>}
      {currentView ? (
        <TableViewBlock
          key={currentView.id}
          block={currentView}
          data={data}
          pending={pending}
          appOwned={appOwned}
          pagesEnabled={pagesEnabled}
          actionsTarget={barActionsSlot}
          onPropertiesSaved={() => edit(() => pageService.loadCachedPage(data.root.id))}
          settingsRequest={settingsRequest}
          settingsAnchorRef={viewMoreAnchorRef}
          onRename={(name) => void edit(() => pageService.updateText(data, currentView.id, name))}
          onDelete={() => {
            if (!window.confirm(`Delete the view "${currentView.text || "Untitled view"}"? Pages that show it will say it was deleted.`)) return;
            selectView(null);
            void edit(() => pageService.deleteBlock(data, currentView.id, table.id));
          }}
        />
      ) : (
        <div className="table-view-empty">{canEditTable ? "No views yet. Add one with + View." : "No views you can use."}</div>
      )}
      {indexesModalOpen && canEditTable && (
        <TableIndexesModal
          data={data}
          pending={pending}
          onClose={() => setIndexesModalOpen(false)}
        />
      )}
      {taskTable && (
        <TaskTableDialog
          data={data}
          table={taskTable}
          tableName={table.text || "Untitled table"}
          onClose={() => setTaskTable(null)}
          onSaved={async () => {
            setTaskTable(null);
          }}
        />
      )}
    </div>
  );
}

/** Centered modal for inspecting, adding, and deleting a table's indexes. */
function TableIndexesModal({ data, pending, onClose }: {
  data: LocalSnapshot;
  pending: boolean;
  onClose: () => void;
}) {
  const table = data.root;
  const [structure, setStructure] = React.useState<TableStructure | null>(null);
  const [error, setError] = React.useState<string | null>(null);

  const load = React.useCallback(async () => {
    setStructure(await tableService.tableStructure(data.workspace.id, table.id));
  }, [data.workspace.id, table.id]);

  React.useEffect(() => {
    void load().catch((reason) => setError(errorMessage(reason)));
  }, [load, data.blocks]);

  async function run(action: () => Promise<void>): Promise<void> {
    try {
      setError(null);
      await action();
      await load();
    } catch (reason) {
      setError(errorMessage(reason));
    }
  }

  const tableInfo = structure?.table ?? null;
  const views = structure?.views ?? [];
  const building = tableInfo?.indexes.some((index) => index.building) ?? false;

  // An index is filled in the background: look again until it is built.
  React.useEffect(() => {
    if (!building) return;
    const timer = window.setInterval(() => void load().catch((reason) => setError(errorMessage(reason))), 2000);
    return () => window.clearInterval(timer);
  }, [building, load]);

  return (
    <Modal
      backdropClassName="table-task-modal-backdrop"
      className="table-task-modal table-indexes-modal"
      aria-labelledby="table-indexes-modal-title"
      onClose={onClose}
    >
      <div className="table-task-modal-header">
        <strong id="table-indexes-modal-title">Indexes</strong>
        <button type="button" aria-label="Close" onClick={onClose}>
          <AppIcon icon={appIcons.close} size={18} />
        </button>
      </div>

      {error && <p className="view-settings-error" role="alert">{error}</p>}
      {!structure && !error && <p className="table-page-note">Loading…</p>}

      {tableInfo && (
        <div className="table-indexes-modal-body">
          {tableInfo.schemaOwnedByApp && (
            <p className="table-indexes-lock-note">
              <AppIcon icon={appIcons.lock} size={13} />
              <span>Indexes on this table are managed by its app&apos;s code. Update them via <code>draftet-app deploy</code>.</span>
            </p>
          )}
          <TableIndexes workspaceId={data.workspace.id} table={tableInfo} views={views} pending={pending} onRun={run} />
        </div>
      )}
    </Modal>
  );
}

type TableInfo = TableStructure["table"];

/** A table's indexes, the views each serves, and the views none does. */
function TableIndexes({ workspaceId, table, views, pending, onRun }: {
  workspaceId: string;
  table: TableInfo;
  views: TableStructure["views"];
  pending: boolean;
  onRun: (action: () => Promise<void>) => Promise<void>;
}) {
  const fieldName = (id: string) => table.fields.find((field) => field.id === id)?.name ?? "deleted field";
  const viewName = (view: TableStructure["views"][number]) => view.name || "Untitled view";
  const emptyRow = { fieldId: "", direction: "asc" as const };
  const [rows, setRows] = React.useState<IndexSpec["fields"][number][]>([emptyRow]);
  const [indexName, setIndexName] = React.useState("");
  const indexFields = table.fields.filter((field) => indexFieldTypes.has(field.type));
  const invertible = new Set(indexFields.filter((field) => indexInvertibleTypes.has(field.type)).map((field) => field.id));
  const chosen = rows.filter((row) => row.fieldId);
  const unindexed = views.filter((view) => view.index.level !== "full");
  const reset = () => {
    setRows([emptyRow]);
    setIndexName("");
  };

  return (
    <section className="table-page-section">
      <p className="table-page-note">
        Views use matching indexes automatically, and app functions query them via <code>.withIndex(name, ...)</code>.
      </p>
      {table.indexes.length === 0 && <p className="table-page-note">No indexes yet.</p>}
      {table.indexes.length > 0 && (
        <ul className="table-page-list">
          {table.indexes.map((index) => {
            const users = views.filter((view) => view.index.indexId === index.id).map((view) => view.index.level === "partial" ? `${viewName(view)} (partial)` : viewName(view));
            return (
              <li key={index.id}>
                <span className="table-page-list-name">
                  {index.name && <code className="app-chip">{index.name}</code>}
                  {describeIndex(index, fieldName)}
                </span>
                <small>{index.building ? "Building…" : users.length > 0 ? `used by ${users.join(", ")}` : "unused"}</small>
                {table.canManage && (
                  <button type="button" className="table-page-icon-button" aria-label="Delete index" disabled={pending} onClick={() => void onRun(() => tableService.deleteIndex(workspaceId, table.id, index.id))}>
                    <AppIcon icon={appIcons.close} size={14} />
                  </button>
                )}
              </li>
            );
          })}
        </ul>
      )}
      {unindexed.length > 0 && (
        <>
          <h3>Views without a full index</h3>
          <ul className="table-page-list">
            {unindexed.map((view) => (
              <li key={view.id}>
                <span className="table-page-list-name">{viewName(view)}</span>
                <small>
                  {view.index.level === "partial" ? "partial index" : "no index"}
                  {view.index.suggestion ? `; fast with ${describeIndex(view.index.suggestion, fieldName)}` : ""}
                </small>
                {table.canManage && view.index.suggestion && (
                  <button type="button" disabled={pending} onClick={() => {
                    const suggestion = view.index.suggestion;
                    if (suggestion) void onRun(() => tableService.createIndex(workspaceId, table.id, suggestion));
                  }}>
                    Add it
                  </button>
                )}
              </li>
            ))}
          </ul>
        </>
      )}
      {table.canManage && (
        <form
          className="table-page-form"
          onSubmit={(event) => {
            event.preventDefault();
            if (chosen.length === 0) return;
            const trimmedName = indexName.trim();
            void onRun(async () => {
              await tableService.createIndex(workspaceId, table.id, {
                fields: chosen,
                ...(trimmedName ? { name: trimmedName } : {}),
              });
              reset();
            });
          }}
        >
          <h3>New index</h3>
          <div className="table-page-row">
            <span className="table-page-label">Name</span>
            <input
              value={indexName}
              aria-label="Index name"
              placeholder="Auto (e.g. by_status)"
              onChange={(event) => setIndexName(event.currentTarget.value)}
            />
          </div>
          {rows.map((row, position) => (
            <div className="table-page-row" key={position}>
              <span className="table-page-label">{position === 0 ? "Fields" : "then"}</span>
              <select value={row.fieldId} aria-label="Field" onChange={(event) => {
                const fieldId = event.currentTarget.value;
                setRows(rows.map((item, at) => at === position ? { fieldId, direction: invertible.has(fieldId) ? item.direction : "asc" } : item));
              }}>
                <option value="">Choose a field</option>
                {indexFields.map((field) => <option key={field.id} value={field.id}>{field.name}</option>)}
              </select>
              {invertible.has(row.fieldId) && (
                <select aria-label="Direction" value={row.direction} onChange={(event) => {
                  const direction = event.currentTarget.value === "desc" ? "desc" as const : "asc" as const;
                  setRows(rows.map((item, at) => at === position ? { ...item, direction } : item));
                }}>
                  <option value="asc">Ascending</option>
                  <option value="desc">Descending</option>
                </select>
              )}
            </div>
          ))}
          <div className="table-page-row">
            {rows.length < 6 && <button type="button" className="table-page-link" onClick={() => setRows([...rows, emptyRow])}>+ field</button>}
          </div>
          <button type="submit" className="table-page-primary" disabled={pending || chosen.length === 0}>Add index</button>
        </form>
      )}
    </section>
  );
}

/** An index as text: "Status, Due (descending)". */
function describeIndex(index: IndexSpec, fieldName: (id: string) => string): string {
  return index.fields.map((field) => field.direction === "desc" ? `${fieldName(field.fieldId)} (descending)` : fieldName(field.fieldId)).join(", ");
}

/** A view of a database placed on a page: until one is chosen, a list of the views to choose from. */
function DatabaseViewBlock({ block, data, pending, onDeleteBlock, onUpdateProperties }: {
  block: StoredBlock;
  data: LocalSnapshot;
  pending: boolean;
  onDeleteBlock: (block: StoredBlock) => Promise<void>;
  onUpdateProperties: (properties: Record<string, unknown>) => Promise<void>;
}) {
  const viewId = typeof block.properties.viewId === "string" ? block.properties.viewId : null;
  return viewId
    ? <EmbeddedView viewId={viewId} workspaceId={data.workspace.id} />
    : <ViewPicker workspaceId={data.workspace.id} pending={pending} onPick={(id) => void onUpdateProperties({ viewId: id })} onCancel={() => void onDeleteBlock(block)} />;
}

function ViewPicker({ workspaceId, pending, onPick, onCancel }: {
  workspaceId: string;
  pending: boolean;
  onPick: (viewId: string) => void;
  onCancel: () => void;
}) {
  const [views, setViews] = React.useState<readonly UsableView[] | null>(null);
  const [error, setError] = React.useState<string | null>(null);
  const [query, setQuery] = React.useState("");

  React.useEffect(() => {
    let active = true;
    tableService.usableViews(workspaceId)
      .then((loaded) => { if (active) setViews(loaded); })
      .catch((reason) => { if (active) setError(errorMessage(reason)); });
    return () => { active = false; };
  }, [workspaceId]);

  const needle = query.trim().toLowerCase();
  const shown = (views ?? []).filter((view) => !needle || `${view.tableName} ${view.name}`.toLowerCase().includes(needle));

  return (
    <div className="database-view-picker">
      <div className="database-view-picker-head">
        <AppIcon icon={appIcons.table} size={16} />
        <input autoFocus placeholder="Choose a view" value={query} disabled={pending} onChange={(event) => setQuery(event.currentTarget.value)} />
        <button type="button" disabled={pending} onClick={onCancel}>cancel</button>
      </div>
      {error && <div className="table-view-empty">{error}</div>}
      {!error && views === null && <div className="table-view-empty">Loading views</div>}
      {views !== null && shown.length === 0 && <div className="table-view-empty">{views.length === 0 ? "No views you can use" : "No matching views"}</div>}
      {shown.map((view) => (
        <button className="database-view-picker-item" type="button" key={view.id} disabled={pending} onClick={() => onPick(view.id)}>
          <span>{view.name || "Untitled view"}</span>
          <small>{view.tableName || "Untitled table"}</small>
        </button>
      ))}
    </div>
  );
}

/** The view a database view block shows, loaded as its own page (`Sync.syncPage`) and kept up to date. */
function EmbeddedView({ viewId, workspaceId }: { viewId: string; workspaceId: string }) {
  const token = useAppStore((state) => state.auth.token);
  const openPage = usePageOpening((state) => state.openPage);
  const [view, setView] = React.useState<LocalSnapshot | null>(null);
  const [state, setState] = React.useState<ViewState | "loading">("loading");
  const [error, setError] = React.useState<string | null>(null);

  const load = React.useCallback(async (active: () => boolean) => {
    const shown = (snapshot: LocalSnapshot | null) => snapshot?.root.id === viewId && snapshot.root.type === "table_view" && snapshot.root.alive ? snapshot : null;
    const cached = shown(await pageService.loadCachedPage(viewId).catch(() => null));
    if (cached && active()) {
      setView(cached);
      setState("usable");
    }
    try {
      await syncService.syncPage(viewId, { onlyIfChanged: true });
      const fresh = shown(await pageService.loadCachedPage(viewId));
      if (fresh) {
        if (active()) {
          setView(fresh);
          setState("usable");
        }
        return;
      }
    } catch (reason) {
      if (cached) return;
      if (active()) setError(errorMessage(reason));
    }
    const answer = await tableService.viewState(workspaceId, viewId).catch(() => null);
    if (!active() || !answer || answer === "usable") return;
    setError(null);
    setView(null);
    setState(answer);
  }, [viewId, workspaceId]);

  React.useEffect(() => {
    let active = true;
    setView(null);
    setState("loading");
    setError(null);
    void load(() => active);
    return () => { active = false; };
  }, [load]);

  React.useEffect(() => {
    if (!token) return;
    let active = true;
    const stop = subscribePageChannel(token, viewId, {
      onBlocksChanged: async (event) => {
        if (event.pageId !== viewId) return;
        await syncService.applyRemoteChange(viewId, event).catch(() => undefined);
        await load(() => active);
      },
    });
    return () => {
      active = false;
      stop();
    };
  }, [token, viewId, load]);

  if (state === "deleted") return <div className="database-view-missing">This view was deleted</div>;
  if (state === "no_access") return <div className="database-view-missing">No access to this view</div>;
  if (!view) return <div className="table-view-empty">{error ?? "Loading view"}</div>;

  const tableId = view.root.parentId;
  return (
    <TableViewBlock
      block={view.root}
      data={view}
      pending={false}
      onPropertiesSaved={async () => {
        const next = await pageService.loadCachedPage(viewId);
        if (next) setView(next);
      }}
      title={(
        <PageLink className="database-view-title" pageId={tableId ?? view.root.id} onNavigate={(pageId) => openPage(pageId, "full")}>
          <AppIcon icon={appIcons.table} size={16} />
          <span>{view.root.text || "Untitled view"}</span>
        </PageLink>
      )}
    />
  );
}

/** A child page in its parent: a link that opens it. */
function ChildPageBlock({ block }: { block: StoredBlock }) {
  const openPage = usePageOpening((state) => state.openPage);
  return (
    <PageLink className="child-page-block" pageId={block.id} onNavigate={(pageId) => openPage(pageId, "full")}>
      {parseIcon(block.properties.icon)
        ? <PageIcon value={block.properties.icon} size={18} />
        : <AppIcon icon={block.type === "table" ? appIcons.table : block.type === "conversation" ? appIcons.conversation : block.type === "agent" ? appIcons.robot : block.type === "app" ? appIcons.window : appIcons.page} size={18} />}
      <span>{block.text || (block.type === "table" ? "Untitled table" : "Untitled")}</span>
    </PageLink>
  );
}

function ImageBlock({
  block,
  pageId,
  workspaceId,
  editor,
  pending,
  onCloseEditor,
  onEditAltText,
  onLiveWidthChange,
  onUpdateProperties,
}: {
  block: StoredBlock;
  pageId: string;
  workspaceId: string;
  editor: ImageEditor;
  pending: boolean;
  onCloseEditor: () => void;
  onEditAltText: () => void;
  onLiveWidthChange?: (width: number | null) => void;
  onUpdateProperties: (properties: Record<string, unknown>) => Promise<void>;
}) {
  const editable = useAppStore((state) => hasCapability(state.authorization.access.resources[pageId], "edit_content"));
  const fileAssetId = typeof block.properties.fileAssetId === "string" ? block.properties.fileAssetId : null;
  const storedCaption = String(block.properties.caption ?? "");
  const storedAltText = String(block.properties.altText ?? "");
  const storedWidth = typeof block.properties.width === "number" && Number.isFinite(block.properties.width)
    ? Math.max(20, Math.min(250, Math.round(block.properties.width)))
    : null;
  const [caption, setCaption] = React.useState(storedCaption);
  const [altText, setAltText] = React.useState(storedAltText);
  const [width, setWidth] = React.useState<number | null>(storedWidth);
  const [resizing, setResizing] = React.useState(false);
  const [imageUrl, setImageUrl] = React.useState<string | null>(null);
  const [error, setError] = React.useState<string | null>(null);
  const [uploading, setUploading] = React.useState(false);
  const figureRef = React.useRef<HTMLElement>(null);
  const mediaRef = React.useRef<HTMLDivElement>(null);
  const captionInputRef = React.useRef<HTMLInputElement>(null);
  const altInputRef = React.useRef<HTMLInputElement>(null);
  const fileInputRef = React.useRef<HTMLInputElement>(null);

  React.useEffect(() => {
    setWidth(storedWidth);
  }, [storedWidth]);

  function startWidthResize(side: "left" | "right", event: React.PointerEvent<HTMLDivElement>) {
    if (!editable || pending) return;
    const colRect = figureRef.current?.getBoundingClientRect();
    const mediaRect = mediaRef.current?.getBoundingClientRect();
    if (!colRect || !mediaRect || colRect.width <= 0 || mediaRect.width <= 0) return;
    event.preventDefault();
    const pane = figureRef.current?.closest<HTMLElement>(".content-shell, .page-peek-content");
    const paneWidth = pane ? pane.getBoundingClientRect().width : window.innerWidth;
    const maxPx = Math.min(colRect.width * 2.5, Math.max(colRect.width, paneWidth - 128));
    const minPx = colRect.width * 0.2;
    const startX = event.clientX;
    const startEdge = side === "right" ? mediaRect.right : mediaRect.left;
    let latestWidth: number | null = width;
    setResizing(true);

    const onMove = (moveEvent: PointerEvent) => {
      const dx = moveEvent.clientX - startX;
      let targetPx: number;
      if (side === "right") {
        const rightEdge = startEdge + dx;
        targetPx = rightEdge > colRect.right ? colRect.width + 2 * (rightEdge - colRect.right) : rightEdge - colRect.left;
      } else {
        const leftEdge = startEdge + dx;
        targetPx = leftEdge < colRect.left ? colRect.width + 2 * (colRect.left - leftEdge) : colRect.width;
      }
      const clampedPx = Math.max(minPx, Math.min(maxPx, targetPx));
      const pct = Math.max(20, Math.min(250, Math.round((clampedPx / colRect.width) * 100)));
      latestWidth = pct >= 98 && pct <= 102 ? 100 : pct;
      setWidth(latestWidth);
      onLiveWidthChange?.(latestWidth);
    };
    const onUp = () => {
      window.removeEventListener("pointermove", onMove);
      window.removeEventListener("pointerup", onUp);
      window.removeEventListener("pointercancel", onUp);
      setResizing(false);
      if (latestWidth !== storedWidth) {
        onUpdateProperties(imageProperties(block, { width: latestWidth })).catch((reason) => {
          setWidth(storedWidth);
          onLiveWidthChange?.(storedWidth);
          setError(reason instanceof Error ? reason.message : "Failed to resize image");
        });
      }
    };

    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointerup", onUp);
    window.addEventListener("pointercancel", onUp);
  }

  // Chosen from the block menu: opened right away, while the click still counts as the person's.
  React.useLayoutEffect(() => {
    if (editor !== "file") return;
    fileInputRef.current?.click();
    onCloseEditor();
  }, [editor, onCloseEditor]);

  async function upload(file: File): Promise<void> {
    setUploading(true);
    setError(null);
    try {
      const asset = await fileService.uploadImage(workspaceId, block.id, file);
      await onUpdateProperties(imageProperties(block, { fileAssetId: asset.id }));
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Failed to upload image");
    } finally {
      setUploading(false);
    }
  }

  React.useEffect(() => {
    setCaption(storedCaption);
  }, [storedCaption]);

  React.useEffect(() => {
    setAltText(storedAltText);
  }, [storedAltText]);

  React.useEffect(() => {
    if (editor === "caption") captionInputRef.current?.focus();
    if (editor === "alt") altInputRef.current?.focus();
  }, [editor]);

  async function saveCaption(): Promise<void> {
    if (caption !== storedCaption) {
      await onUpdateProperties(imageProperties(block, { caption }));
    }
    onCloseEditor();
  }

  async function saveAltText(): Promise<void> {
    if (altText !== storedAltText) {
      await onUpdateProperties(imageProperties(block, { altText }));
    }
    onCloseEditor();
  }

  const imageRefreshedRef = React.useRef<string | null>(null);

  React.useEffect(() => {
    let active = true;
    imageRefreshedRef.current = null;
    setImageUrl(null);
    setError(null);

    if (fileAssetId) {
      void fileService.getFileUrl(fileAssetId).then(
        (info) => {
          if (active) setImageUrl(info.url);
        },
        (reason) => {
          if (active) setError(reason instanceof Error ? reason.message : "Image unavailable");
        },
      );
    }

    return () => {
      active = false;
    };
  }, [fileAssetId]);

  function handleImageError() {
    if (!fileAssetId || imageRefreshedRef.current === fileAssetId) return;
    imageRefreshedRef.current = fileAssetId;
    void fileService.getFileUrl(fileAssetId, { forceRefresh: true }).then(
      (info) => setImageUrl(info.url),
      (reason) => setError(reason instanceof Error ? reason.message : "Image unavailable"),
    );
  }

  const isWide = width !== null && width > 100;
  const widthStyle = width !== null ? ({ "--block-width": `${width}%` } as React.CSSProperties) : undefined;

  return (
    <figure ref={figureRef} className="image-block" data-resizing={resizing ? "true" : undefined}>
      <div
        ref={mediaRef}
        className="image-media"
        data-has-width={width !== null ? "true" : undefined}
        data-wide={isWide ? "true" : undefined}
        style={widthStyle}
      >
        <input
          ref={fileInputRef}
          className="image-settings-file-input"
          type="file"
          accept="image/png,image/jpeg,image/gif,image/webp"
          disabled={pending || uploading}
          onChange={(event) => {
            const file = event.currentTarget.files?.[0];
            event.currentTarget.value = "";
            if (file) void upload(file);
          }}
        />
        {uploading ? (
          <div className="image-block-placeholder">Uploading image</div>
        ) : imageUrl ? (
          <>
            <img src={imageUrl} alt={storedAltText} onError={handleImageError} />
            {editable && (
              <>
                {isWide && (
                  <div
                    className="block-resize-edge block-resize-edge-left"
                    role="separator"
                    aria-orientation="vertical"
                    aria-label="Resize image width"
                    onPointerDown={(event) => startWidthResize("left", event)}
                  >
                    <span className="block-resize-pill" aria-hidden="true" />
                  </div>
                )}
                <div
                  className="block-resize-edge block-resize-edge-right"
                  role="separator"
                  aria-orientation="vertical"
                  aria-label="Resize image width"
                  onPointerDown={(event) => startWidthResize("right", event)}
                >
                  <span className="block-resize-pill" aria-hidden="true" />
                </div>
              </>
            )}
          </>
        ) : fileAssetId && !error ? (
          <div className="image-block-placeholder">Loading image</div>
        ) : (
          <div className="image-block-placeholder">{error ?? "Open block settings to choose an image"}</div>
        )}
        {(storedAltText.trim() || editor === "alt") && (
          <div className="image-alt-control">
            <button className="image-alt-button" type="button" onClick={onEditAltText}>
              ALT
            </button>
            {editor === "alt" && (
              <div className="image-alt-editor">
                <input
                  ref={altInputRef}
                  value={altText}
                  placeholder="Describe this image"
                  aria-label="Image alternative text"
                  disabled={pending}
                  onChange={(event) => setAltText(event.currentTarget.value)}
                  onBlur={() => void saveAltText()}
                  onKeyDown={(event) => {
                    if (event.key === "Enter") {
                      event.preventDefault();
                      event.currentTarget.blur();
                    }
                    if (event.key === "Escape") {
                      setAltText(storedAltText);
                      onCloseEditor();
                    }
                  }}
                />
              </div>
            )}
          </div>
        )}
      </div>
      {(storedCaption.trim() || editor === "caption") && (
        <figcaption
          className="image-caption"
          data-wide={isWide ? "true" : undefined}
          style={isWide ? widthStyle : undefined}
        >
          <input
            ref={captionInputRef}
            value={caption}
            placeholder="Add a caption"
            aria-label="Image caption"
            disabled={pending}
            onChange={(event) => setCaption(event.currentTarget.value)}
            onBlur={() => void saveCaption()}
            onKeyDown={(event) => {
              if (event.key === "Enter") {
                event.preventDefault();
                event.currentTarget.blur();
              }
              if (event.key === "Escape") {
                setCaption(storedCaption);
                onCloseEditor();
              }
            }}
          />
        </figcaption>
      )}
    </figure>
  );
}

function imageProperties(block: StoredBlock, updates: Record<string, unknown>): Record<string, unknown> {
  const properties = { ...block.properties };
  delete properties.captionEnabled;
  return { ...properties, ...updates };
}

function ListBlock({
  block,
  marker,
  pending,
  onChangeType,
  onDeleteBlock,
  onFocus,
}: {
  block: StoredBlock;
  marker: string;
  pending: boolean;
  onChangeType: (block: StoredBlock, type: BlockType) => void;
  onDeleteBlock: (block: StoredBlock) => Promise<void>;
  onFocus: () => void;
}) {
  return (
    <div className="list-block" data-marker={marker === "•" ? "bullet" : "number"}>
      <span>{marker}</span>
      <BlockTitleEditor block={block} pending={pending} onChangeType={onChangeType} onDeleteBlock={onDeleteBlock} onFocus={onFocus} />
    </div>
  );
}

function CalloutBlock({
  block,
  pending,
  onChangeType,
  onDeleteBlock,
  onFocus,
  onUpdateProperties,
}: {
  block: StoredBlock;
  pending: boolean;
  onChangeType: (block: StoredBlock, type: BlockType) => void;
  onDeleteBlock: (block: StoredBlock) => Promise<void>;
  onFocus: () => void;
  onUpdateProperties: (properties: Record<string, unknown>) => Promise<void>;
}) {
  const workspaceId = useAppStore((state) => state.auth.workspaceId);
  const icon = String(block.properties.icon ?? "info");
  const color = String(block.properties.color ?? "gray");
  return (
    <div className="callout-block" {...colorAttributes(color)}>
      {pending || !workspaceId
        ? <span className="callout-icon"><PageIcon value={icon} size={20} /></span>
        : <IconPickerPopover
            value={icon === "info" ? null : icon}
            label="Callout icon"
            // A callout always has an icon: removing it goes back to the light bulb.
            onChange={(next) => void onUpdateProperties({ ...block.properties, icon: next ?? "info" })}
            onUpload={(file) => uploadIcon(workspaceId, block.id, file)}
            trigger={<TriggerButton className="callout-icon" aria-label="Change icon"><PageIcon value={icon} size={20} /></TriggerButton>}
          />}
      <BlockTitleEditor block={block} pending={pending} onChangeType={onChangeType} onDeleteBlock={onDeleteBlock} onFocus={onFocus} />
      {!pending && workspaceId && <ColorPickerButton
        className="callout-color"
        label="Callout color"
        value={color}
        sample="highlight"
        onPick={(next) => void onUpdateProperties({ ...block.properties, color: next })}
      />}
    </div>
  );
}

function TodoBlock({
  block,
  pending,
  onChangeType,
  onDeleteBlock,
  onFocus,
  onToggleTodo,
}: {
  block: StoredBlock;
  pending: boolean;
  onChangeType: (block: StoredBlock, type: BlockType) => void;
  onDeleteBlock: (block: StoredBlock) => Promise<void>;
  onFocus: () => void;
  onToggleTodo: () => void;
}) {
  return (
    <div className="todo-block" data-checked={block.properties.checked === true || undefined}>
      <button className="checkbox" type="button" disabled={pending} aria-label="Done" aria-pressed={block.properties.checked === true} onClick={onToggleTodo}>
        {block.properties.checked === true && <AppIcon icon={appIcons.check} size={14} />}
      </button>
      <BlockTitleEditor block={block} pending={pending} onChangeType={onChangeType} onDeleteBlock={onDeleteBlock} onFocus={onFocus} />
    </div>
  );
}

// Views on a table's copy render only the rows on screen, at a fixed height (`table-view-body`).
const tableRowHeight = 33;
// Rows loaded around those on screen.
const localWindowRows = 120;

const localWindowMargin = 40;
// Browsers cap an element's height; past it the space of a row shrinks.
const maxTableBodyHeight = 12_000_000;

function tableRowSpace(total: number): number {
  return Math.min(tableRowHeight, maxTableBodyHeight / Math.max(total, 1));
}

function TableViewBlock({
  block,
  data,
  title,
  pending,
  appOwned = false,
  pagesEnabled: pagesEnabledProp,
  actionsTarget,
  onPropertiesSaved,
  onRename,
  onDelete,
  settingsRequest = 0,
  settingsAnchorRef,
}: {
  block: StoredBlock;
  data?: LocalSnapshot;
  /** Shown at the start of the header: what the view is, where it isn't the page's own. */
  title?: React.ReactNode;
  pending: boolean;
  appOwned?: boolean;
  pagesEnabled?: boolean;
  /** Optional container in a parent bar (e.g. `.database-bar`) to host Filter/Sort/Search controls. */
  actionsTarget?: HTMLElement | null;
  /** Refreshes the parent snapshot from SQLite right after view properties are saved. */
  onPropertiesSaved?: () => Promise<unknown> | void;
  /** Renames or deletes the view, where its table shows it. */
  onRename?: (name: string) => void;
  onDelete?: () => void;
  /** Toggles the view's settings each time it changes (its tab's menu). */
  settingsRequest?: number;
  settingsAnchorRef?: React.RefObject<HTMLElement | null>;
}) {
  const openPage = usePageOpening((state) => state.openPage);
  const tableBlockId = typeof block.properties.tableBlockId === "string" ? block.properties.tableBlockId : null;
  const viewId = block.id;
  const access = useAppStore((state) => state.authorization.access);
  const canEditTable = Boolean(tableBlockId && hasCapability(access.resources[tableBlockId], "edit_content"));
  // Rows loaded from the device's kept copy (or just created locally) don't have per-row access
  // entries yet, so fall back to the table's edit capability while still honoring any known row mask.
  const canEditRow = (rowId: string) =>
    access.resources[rowId] !== undefined
      ? hasCapability(access.resources[rowId], "edit_content")
      : canEditTable;
  const [table, setTable] = React.useState<TableSyncResponse | null>(null);
  const [inspectRowId, setInspectRowId] = React.useState<string | null>(null);
  const rowPagesEnabled = (pagesEnabledProp ?? true) && table?.pagesEnabled !== false;
  React.useEffect(() => {
    if (rowPagesEnabled) setInspectRowId(null);
  }, [rowPagesEnabled, tableBlockId]);
  const openRow = React.useCallback((rowId: string) => {
    if (rowPagesEnabled) openPage(rowId, "side");
    else setInspectRowId(rowId);
  }, [openPage, rowPagesEnabled]);
  const schemaOwnedByApp = Boolean(appOwned || table?.schemaOwnedByApp);
  const canManageTable = Boolean(tableBlockId && hasCapability(access.resources[tableBlockId], "manage_resource") && !schemaOwnedByApp);
  const [addingField, setAddingField] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [openFieldId, setOpenFieldId] = React.useState<string | null>(null);
  const [settingsOpen, setSettingsOpen] = React.useState(false);
  // Optimistic overlay for view properties so lock/unlock, save-to-view, and layout edits take
  // effect synchronously before the parent snapshot reloads from SQLite or the server echoes back.
  const [pendingProperties, setPendingProperties] = React.useState<Record<string, unknown> | null>(null);
  const inflightPropsRef = React.useRef(0);
  React.useEffect(() => {
    setPendingProperties(null);
  }, [viewId]);
  React.useEffect(() => {
    if (inflightPropsRef.current === 0) setPendingProperties(null);
  }, [block.properties]);
  const viewProps = pendingProperties ?? block.properties;
  const viewType: TableViewType = normalizeViewType(viewProps.viewType);
  const viewHtml = typeof viewProps.html === "string" ? viewProps.html : "";
  const [htmlEditing, setHtmlEditing] = React.useState(false);
  const viewSettingsButtonRef = React.useRef<HTMLButtonElement>(null);
  const [headerActionsSlot, setHeaderActionsSlot] = React.useState<HTMLDivElement | null>(null);
  React.useEffect(() => {
    setHtmlEditing(false);
  }, [viewId]);
  const lastSettingsRequestRef = React.useRef(settingsRequest);
  React.useEffect(() => {
    if (settingsRequest !== lastSettingsRequestRef.current) {
      lastSettingsRequestRef.current = settingsRequest;
      setSettingsOpen((open) => !open);
    }
  }, [settingsRequest]);
  // The view's locked filter and its defaults; the reader's own changes to the defaults (none
  // while `undefined`), until they leave. A locked order can't be changed.
  const filterProperty = (value: unknown) => value && typeof value === "object" && Object.keys(value).length > 0 ? (value as TableFilter) : null;
  const lockedFilter = filterProperty(viewProps.filter);
  const defaultFilter = filterProperty(viewProps.defaultFilter);
  const defaultSort = Array.isArray(viewProps.sort) ? (viewProps.sort as TableOrder[]) : [];
  const sortLocked = viewProps.sortLocked === true;
  const [readerFilter, setReaderFilter] = React.useState<TableFilter | null | undefined>(undefined);
  const [readerSort, setReaderSort] = React.useState<TableOrder[] | null>(null);
  const shownFilter = readerFilter === undefined ? defaultFilter : readerFilter;
  const shownSort = sortLocked ? defaultSort : readerSort ?? defaultSort;
  const hasPendingProperties = pendingProperties !== null;
  const readerQueryKey = JSON.stringify([readerFilter === undefined ? "default" : completePart(readerFilter), sortLocked ? null : readerSort, lockedFilter, defaultFilter, defaultSort, hasPendingProperties]);
  const readerQuery = React.useMemo<ViewQuery | undefined>(
    () => (readerFilter !== undefined || (readerSort && !sortLocked) || hasPendingProperties ? { filter: bothFilters(lockedFilter, completePart(shownFilter)), orderBy: shownSort } : undefined),
    [readerQueryKey],
  );
  const indexes = useIndexCheck(data?.workspace.id ?? null, tableBlockId, viewId, readerQuery, readerQueryKey, Boolean(data) && canManageTable);
  const [indexesOpen, setIndexesOpen] = React.useState(false);
  const [fieldVisibility, setFieldVisibility] = React.useState<Record<string, boolean>>({});
  const [relatedTables, setRelatedTables] = React.useState<Record<string, TableSyncResponse>>({});
  const [draggedRowId, setDraggedRowId] = React.useState<string | null>(null);
  const [rowDropTarget, setRowDropTarget] = React.useState<{ rowId: string; position: "before" | "after" } | null>(null);
  const [draggedFieldId, setDraggedFieldId] = React.useState<string | null>(null);
  const [fieldDropTarget, setFieldDropTarget] = React.useState<{ fieldId: string; position: "before" | "after" } | null>(null);
  const [inlineRowDraft, setInlineRowDraft] = React.useState("");
  const [creatingInlineRow, setCreatingInlineRow] = React.useState(false);
  const [inlineRowError, setInlineRowError] = React.useState<string | null>(null);
  const [loadingMoreRows, setLoadingMoreRows] = React.useState(false);
  const [focusRowId, setFocusRowId] = React.useState<string | null>(null);
  const inlineRowDraftRef = React.useRef("");
  const inlineCreationRef = React.useRef<Promise<void> | null>(null);
  const inlineCreatedRowIdRef = React.useRef<string | null>(null);
  const enterCreationRef = React.useRef<Promise<void> | null>(null);
  const tableRef = React.useRef<TableSyncResponse | null>(null);
  const reloadSeqRef = React.useRef(0);
  const tableRefreshQueueRef = React.useRef<Promise<void>>(Promise.resolve());
  const relatedLoadingRef = React.useRef(new Set<string>());

  React.useEffect(() => {
    tableRef.current = table;
  }, [table]);

  React.useEffect(() => {
    const value = block.properties.fieldVisibility;
    setFieldVisibility(value && typeof value === "object" && !Array.isArray(value) ? value as Record<string, boolean> : {});
  }, [block.properties.fieldVisibility]);

  // Searching shows only the rows whose title contains the text, from the top.
  const [searchOpen, setSearchOpen] = React.useState(false);
  const [searchDraft, setSearchDraft] = React.useState("");
  const [search, setSearch] = React.useState("");
  const searchedRef = React.useRef("");
  React.useEffect(() => {
    const timer = window.setTimeout(() => setSearch(searchDraft.trim()), 200);
    return () => window.clearTimeout(timer);
  }, [searchDraft]);
  // The view's query with the search on top: only rows whose title contains it.
  const titleFieldId = table?.fields.find((field) => field.type === "title")?.id ?? null;
  const shownQuery = React.useMemo<ViewQuery | undefined>(() => {
    if (!search || !titleFieldId) return readerQuery;
    const condition: TableFilter = { fieldId: titleFieldId, operator: "contains", value: search };
    return {
      filter: bothFilters(readerQuery ? readerQuery.filter : bothFilters(lockedFilter, defaultFilter), condition),
      orderBy: readerQuery ? readerQuery.orderBy : shownSort,
    };
  }, [readerQuery, readerQueryKey, search, titleFieldId]);

  const reload = React.useCallback(async () => {
    if (!tableBlockId) return;
    const seq = ++reloadSeqRef.current;
    try {
      setError(null);
      const offset = searchedRef.current === search ? (tableRef.current?.local?.offset ?? 0) : 0;
      searchedRef.current = search;
      const next = await tableService.syncTable(tableBlockId, viewId, localWindowRows, offset, shownQuery);
      if (seq !== reloadSeqRef.current) return;
      tableRef.current = next;
      setTable(next);
    } catch (err) {
      if (seq !== reloadSeqRef.current) return;
      setError(err instanceof Error ? err.message : "Failed to load table");
    }
  }, [tableBlockId, viewId, shownQuery]);

  async function persistViewProperties(nextProperties: Record<string, unknown>): Promise<void> {
    if (!data) return;
    const prevPending = pendingProperties;
    inflightPropsRef.current += 1;
    setPendingProperties(nextProperties);
    try {
      await tableService.setViewQuery(data, block.id, nextProperties);
      await onPropertiesSaved?.();
      inflightPropsRef.current -= 1;
      if (inflightPropsRef.current === 0) setPendingProperties(null);
    } catch (err) {
      inflightPropsRef.current -= 1;
      if (inflightPropsRef.current === 0) setPendingProperties(prevPending);
      throw err;
    }
  }

  async function saveView(patch: ViewQueryPatch): Promise<void> {
    if (!data) return;
    const properties = { ...viewProps };
    if ("filter" in patch) properties.filter = patch.filter ?? {};
    if ("defaultFilter" in patch) properties.defaultFilter = patch.defaultFilter ?? {};
    if (patch.sort) properties.sort = patch.sort;
    if (patch.sortLocked !== undefined) properties.sortLocked = patch.sortLocked;

    const prevReaderFilter = readerFilter;
    const prevReaderSort = readerSort;
    if ("readerFilter" in patch) {
      setReaderFilter(patch.readerFilter);
    } else if ("defaultFilter" in patch && !("filter" in patch)) {
      setReaderFilter(undefined);
    }
    if (patch.sort) setReaderSort(null);

    try {
      await persistViewProperties(properties);
    } catch (err) {
      setReaderFilter(prevReaderFilter);
      setReaderSort(prevReaderSort);
      throw err;
    }
  }

  async function updateViewProps(patch: Record<string, unknown>): Promise<void> {
    await persistViewProperties({ ...viewProps, ...patch });
  }

  async function saveViewHtml(nextHtml: string): Promise<void> {
    await persistViewProperties({ ...viewProps, viewType: "html", html: nextHtml });
  }

  async function changeViewType(nextType: TableViewType): Promise<void> {
    const nextProps: Record<string, unknown> = { ...viewProps, viewType: nextType };
    if (nextType === "html" && (!viewHtml || viewHtml.trim() === "")) {
      nextProps.html = DEFAULT_HTML_TABLE_VIEW;
    }
    await persistViewProperties(nextProps);
  }

  async function createRowWithCells(
    initialCells: Array<{ fieldId: string; value: unknown }> = [],
    initialTitle?: string,
  ): Promise<void> {
    if (!data || !tableBlockId || !canEditTable) return;
    await runMutation(async () => {
      const rowId = await tableService.createRow(data, tableBlockId);
      if (titleField && initialTitle && initialTitle.trim()) {
        await tableService.setCell(data, tableBlockId, rowId, titleField.id, initialTitle.trim());
      }
      for (const cell of initialCells) {
        await tableService.setCell(
          data,
          tableBlockId,
          rowId,
          cell.fieldId,
          cell.value as Parameters<typeof tableService.setCell>[4],
        );
      }
    });
  }

  /** What the cell shows: what an edit of it started from. */
  function shownValue(rowId: string, fieldId: string): unknown {
    return mergedValuesByCell.get(`${rowId}:${fieldId}`)?.value ?? null;
  }

  async function setLayoutCell(rowId: string, fieldId: string, value: unknown): Promise<void> {
    if (!data || !tableBlockId) return;
    await runMutation(() =>
      tableService.setCell(data, tableBlockId, rowId, fieldId, value as Parameters<typeof tableService.setCell>[4], { base: shownValue(rowId, fieldId) }),
    );
  }

  async function moveBoardCard(
    rowId: string,
    groupFieldId: string,
    nextGroupValue: unknown,
    groupChanged: boolean,
    beforeRowId: string | null | undefined,
  ): Promise<void> {
    if (!data || !tableBlockId) return;
    await runMutation(async () => {
      if (groupChanged) {
        await tableService.setCell(
          data,
          tableBlockId,
          rowId,
          groupFieldId,
          nextGroupValue as Parameters<typeof tableService.setCell>[4],
          { base: shownValue(rowId, groupFieldId) },
        );
      }
      if (beforeRowId !== undefined && viewId) {
        await tableService.reorderRow(data, tableBlockId, viewId, rowId, beforeRowId);
      }
    });
  }

  // On the table's copy: the rows around those on screen, loaded as the view scrolls or changes.
  const bodyRef = React.useRef<HTMLDivElement>(null);
  const windowRequestRef = React.useRef(0);
  const loadLocalWindow = React.useCallback(async (offset: number) => {
    const current = tableRef.current;
    if (!current?.local || !tableBlockId) return;
    const request = ++windowRequestRef.current;
    const actorId = useAppStore.getState().auth.actorId;
    if (!actorId) return;
    const window = await tableService.localTableWindow(tableBlockId, viewId ?? null, current.viewQuery, actorId, offset, localWindowRows).catch(() => null);
    if (request !== windowRequestRef.current) return;
    if (!window) return void reload();
    const next = { ...(tableRef.current ?? current), ...window };
    tableRef.current = next;
    setTable(next);
  }, [reload, tableBlockId, viewId]);

  // The rows on screen (`first` to `last`): those rendered, out of the window loaded around them.
  const [onScreen, setOnScreen] = React.useState({ first: 0, last: 40 });
  const localTotal = table?.local?.total ?? null;
  React.useEffect(() => {
    if (localTotal === null) return;
    let frame = 0;
    const update = () => {
      frame = 0;
      const body = bodyRef.current;
      const current = tableRef.current;
      if (!body || !current?.local) return;
      const { total, offset } = current.local;
      const scroll = body.closest<HTMLElement>(".table-view-scroll");
      const viewportTop = scroll ? Math.max(0, scroll.getBoundingClientRect().top) : 0;
      const viewportHeight = scroll ? Math.min(window.innerHeight, scroll.clientHeight || window.innerHeight) : window.innerHeight;
      const first = Math.min(total, Math.max(0, Math.floor((viewportTop - body.getBoundingClientRect().top) / tableRowSpace(total))));
      const last = Math.min(total, first + Math.ceil(viewportHeight / tableRowHeight) + 2);
      setOnScreen((shown) => (Math.abs(shown.first - first) < 4 && shown.last >= last ? shown : { first, last }));
      if (first >= offset && last <= offset + current.rows.length) return;
      void loadLocalWindow(Math.max(0, first - localWindowMargin));
    };
    const schedule = () => {
      if (!frame) frame = requestAnimationFrame(update);
    };
    window.addEventListener("scroll", schedule, true);
    window.addEventListener("resize", schedule);
    schedule();
    return () => {
      if (frame) cancelAnimationFrame(frame);
      window.removeEventListener("scroll", schedule, true);
      window.removeEventListener("resize", schedule);
    };
  }, [localTotal, loadLocalWindow]);

  // Rollups computed on this device read their related tables' copies (`computedRollupValues`).
  const rollupTableIds = React.useMemo(() => {
    const fields = table?.fields ?? [];
    return new Set(
      fields
        .filter((field) => field.type === "rollup" && !field.stored)
        .map((field) => fields.find((item) => item.id === field.config.relationFieldId)?.config.targetTableId)
        .filter((id): id is string => typeof id === "string"),
    );
  }, [table?.fields]);

  React.useEffect(() => {
    if (!tableBlockId) return;
    const handle = (event: Event) => {
      const changedId = (event as CustomEvent<{ tableId: string }>).detail.tableId;
      if (changedId !== tableBlockId && !(tableRef.current?.local && rollupTableIds.has(changedId))) return;
      // Reload full table metadata + rows for this table (so field/option changes show up
      // immediately), and only the row window when a related rollup target changed.
      if (changedId === tableBlockId) void reload();
      else if (tableRef.current?.local) void loadLocalWindow(tableRef.current.local.offset);
      else void reload();
    };
    window.addEventListener("local_table_changed", handle);
    return () => window.removeEventListener("local_table_changed", handle);
  }, [loadLocalWindow, reload, rollupTableIds, tableBlockId]);

  // What couldn't load offline loads once the connection is back.
  const online = useAppStore((state) => state.sync.connection === "online");
  React.useEffect(() => {
    if (online && error) void reload();
  }, [online, reload]);

  const reloadRelatedTable = React.useCallback(async (tableId: string) => {
    const related = await tableService.syncTable(tableId);
    setRelatedTables((current) => ({ ...current, [tableId]: related }));
  }, []);

  React.useEffect(() => {
    void reload();
  }, [reload]);

  React.useEffect(() => {
    if (!tableBlockId) return;

    function handleTableChanged(event: Event) {
      const detail = (event as CustomEvent<{ tableId?: string; rowIds?: string[] }>).detail;
      if (detail?.tableId !== tableBlockId) return;

      // Rows: views on the table's copy follow it (`local_table_changed`), the others their live
      // query. What isn't about rows (fields, the view) loads the table again.
      if (detail.rowIds?.length) return;

      tableRefreshQueueRef.current = tableRefreshQueueRef.current
        .then(() => reload())
        .catch((reason) => {
          setError(reason instanceof Error ? reason.message : "Failed to refresh table rows");
        });
    }

    window.addEventListener("table_changed", handleTableChanged);
    return () => window.removeEventListener("table_changed", handleTableChanged);
  }, [reload, tableBlockId]);

  // A view of a table this device doesn't keep shows its rows live (`Backend.LiveQueries`): the
  // rows loaded, up to what one query returns, come again whenever a write may change them.
  const liveKey =
    table && !table.local
      ? JSON.stringify([table.tableId, table.viewId, table.query, Math.min(Math.max(table.rows.length, table.page.limit), 200)])
      : null;
  React.useEffect(() => {
    const current = tableRef.current;
    if (!liveKey || !current || current.local) return;
    return liveTableRows(
      current,
      (result) => {
        const latest = tableRef.current;
        if (!latest || latest.local) return;
        const returned = new Set(result.rows.map((row) => row.id));
        // Rows loaded past those the query returns stay as they were.
        const rest = result.page.hasMore ? latest.rows.slice(result.rows.length).filter((row) => !returned.has(row.id)) : [];
        const restIds = new Set(rest.map((row) => row.id));
        const byId = <T extends { id: string }>(current: T[], incoming: T[]) => Array.from(new Map([...current, ...incoming].map((item) => [item.id, item])).values());
        const next = {
          ...latest,
          syncedAt: result.syncedAt,
          rows: [...result.rows, ...rest],
          values: [...result.values, ...latest.values.filter((value) => restIds.has(value.rowId))],
          actors: byId(latest.actors, result.actors),
          people: byId(latest.people, result.people),
          page: rest.length > 0 ? latest.page : result.page,
          query: result.query,
        };
        tableRef.current = next;
        setTable(next);
      },
      (reason) => setError(reason),
    );
  }, [liveKey]);

  React.useEffect(() => {
    const targetIds = Array.from(new Set(
      (table?.fields ?? [])
        .filter((field) => field.type === "relation" && typeof field.config.targetTableId === "string")
        .map((field) => String(field.config.targetTableId)),
    ));
    // Each loads once, also while the view's rows change meanwhile.
    const missing = targetIds.filter((id) => !relatedTables[id] && !relatedLoadingRef.current.has(id));
    if (missing.length === 0) return;
    for (const id of missing) relatedLoadingRef.current.add(id);
    // Their fields: rows come by title (`rowTitles`, `searchRows`).
    void Promise.all(missing.map(async (id) => [id, await tableService.syncTable(id, undefined, 0)] as const))
      .then((items) => setRelatedTables((current) => ({ ...current, ...Object.fromEntries(items) })))
      .catch((reason) => setError(reason instanceof Error ? reason.message : "Failed to load related table"))
      .finally(() => {
        for (const id of missing) relatedLoadingRef.current.delete(id);
      });
  }, [table, relatedTables]);

  // Titles of the rows relation cells point to, for the rows loaded.
  const [relationTitles, setRelationTitles] = React.useState<Record<string, string>>({});
  React.useEffect(() => {
    if (!table) return;
    const targets = new Map<string, string>();
    for (const field of table.fields) {
      if (field.type === "relation" && typeof field.config.targetTableId === "string") targets.set(field.id, field.config.targetTableId);
    }
    const idsByTable = new Map<string, Set<string>>();
    for (const value of table.values) {
      const target = targets.get(value.fieldId);
      if (!target || !Array.isArray(value.value)) continue;
      const ids = idsByTable.get(target) ?? new Set<string>();
      for (const id of value.value) if (typeof id === "string") ids.add(id);
      idsByTable.set(target, ids);
    }
    let active = true;
    void Promise.all([...idsByTable].map(([tableId, ids]) => tableService.rowTitles(tableId, [...ids], relatedTables[tableId])))
      .then((found) => {
        if (active) setRelationTitles(Object.assign({}, ...found));
      })
      .catch(() => undefined);
    return () => {
      active = false;
    };
  }, [table, relatedTables]);

  const valuesByCell = React.useMemo(() => {
    const values = new Map<string, TableSyncResponse["values"][number]>();
    for (const value of table?.values ?? []) values.set(`${value.rowId}:${value.fieldId}`, value);
    return values;
  }, [table]);

  async function runMutation(mutation: () => Promise<void>): Promise<void> {
    try {
      setError(null);
      await mutation();
      // The copy catches up right away, without waiting for the server to say it changed.
      if (tableRef.current?.local && data && tableBlockId) await tableSyncService.sync(data.workspace.id, tableBlockId);
      await reload();
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Table update failed");
    }
  }

  /** `false` when the change wasn't taken, not even on this device. */
  async function runCellMutation(mutation: () => Promise<void>): Promise<boolean> {
    try {
      setError(null);
      await mutation();
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Table update failed");
      return false;
    }
    // Kept tables already have the cell change written to SQLite; reload immediately without
    // waiting for the background outbox flush + server sync round-trip.
    await reload();
    return true;
  }

  async function setVisible(field: TableField, visible: boolean): Promise<void> {
    if (!data || !tableBlockId || !viewId) return;
    const previous = fieldVisibility[field.id] ?? defaultFieldVisibility(field);
    setFieldVisibility((current) => ({ ...current, [field.id]: visible }));
    try {
      setError(null);
      await tableService.setFieldVisibility(data, viewId, tableBlockId, field.id, visible);
    } catch (reason) {
      setFieldVisibility((current) => ({ ...current, [field.id]: previous }));
      setError(reason instanceof Error ? reason.message : "Failed to update field visibility");
    }
  }

  const visibleFields = (table?.fields ?? []).filter((field) => fieldVisibility[field.id] ?? defaultFieldVisibility(field));
  const titleField = (table?.fields ?? []).find((field) => field.type === "title");
  const titleVisible = visibleFields.some((field) => field.type === "title");

  function updateInlineRowDraft(value: string): void {
    inlineRowDraftRef.current = value;
    setInlineRowDraft(value);
  }

  function startInlineRowCreation(): Promise<void> {
    if (inlineCreationRef.current) return inlineCreationRef.current;
    if (!data || !tableBlockId || !titleField) return Promise.resolve();

    setCreatingInlineRow(true);
    setInlineRowError(null);

    const creation = createInlineTableRow({
      createRow: async () => {
        if (inlineCreatedRowIdRef.current) return inlineCreatedRowIdRef.current;
        const rowId = await tableService.createRow(data, tableBlockId);
        inlineCreatedRowIdRef.current = rowId;
        return rowId;
      },
      getDraft: () => inlineRowDraftRef.current,
      setTitle: (rowId, title) => tableService.setCell(data, tableBlockId, rowId, titleField.id, title || null),
      reload,
    })
      .then((rowId) => {
        inlineCreatedRowIdRef.current = null;
        updateInlineRowDraft("");
        setFocusRowId(rowId);
      })
      .catch((reason) => {
        setInlineRowError(reason instanceof Error ? reason.message : "Failed to create row");
      })
      .finally(() => {
        inlineCreationRef.current = null;
        setCreatingInlineRow(false);
      });

    inlineCreationRef.current = creation;
    return creation;
  }

  function handleTitleEnter(rowId: string, nextTitle: string, previousTitle: string): Promise<boolean> {
    if (!data || !tableBlockId || !titleField) return Promise.resolve(false);
    // The last one still creates its row: only the title is left to save.
    if (enterCreationRef.current) {
      if (nextTitle === previousTitle) return Promise.resolve(true);
      return runCellMutation(() => tableService.setCell(data, tableBlockId, rowId, titleField.id, nextTitle || null, { local: Boolean(table?.local), base: previousTitle || null }));
    }

    setError(null);
    let saved = nextTitle === previousTitle;
    const creation = (async () => {
      const rowIndex = table?.rows.findIndex((row) => row.id === rowId) ?? -1;
      const nextRowId = rowIndex >= 0 ? table?.rows[rowIndex + 1]?.id : undefined;
      const titleChanged = nextTitle !== previousTitle;

      if (titleChanged) {
        await tableService.setCell(data, tableBlockId, rowId, titleField.id, nextTitle || null, { local: Boolean(table?.local), base: previousTitle || null });
        saved = true;
      }

      if (nextRowId) {
        if (titleChanged) await reload();
        setFocusRowId(nextRowId);
        return;
      }

      const newRowId = await tableService.createRow(data, tableBlockId);
      await reload();
      setFocusRowId(newRowId);
    })()
      .catch((reason) => {
        setError(reason instanceof Error ? reason.message : "Failed to create row");
      })
      .finally(() => {
        enterCreationRef.current = null;
      });

    enterCreationRef.current = creation;
    return creation.then(() => saved);
  }

  function dropRow(targetRowId: string, position: "before" | "after"): void {
    if (!data || !tableBlockId || !viewId || !table || !draggedRowId) return;
    const beforeRowId = beforeRowIdForDrop(table.rows.map((row) => row.id), draggedRowId, targetRowId, position);
    if (beforeRowId === undefined) return;
    const rowId = draggedRowId;
    setDraggedRowId(null);
    setRowDropTarget(null);
    void runMutation(() => tableService.reorderRow(data, tableBlockId, viewId, rowId, beforeRowId));
  }

  function dropField(targetFieldId: string, position: "before" | "after"): void {
    if (!data || !tableBlockId || !draggedFieldId) return;
    const beforeFieldId = beforeFieldIdForDrop(visibleFields.map((field) => field.id), draggedFieldId, targetFieldId, position);
    if (beforeFieldId === undefined) return;
    const fieldId = draggedFieldId;
    setDraggedFieldId(null);
    setFieldDropTarget(null);
    void runMutation(() => tableService.reorderViewField(data, block.id, tableBlockId, fieldId, beforeFieldId));
  }

  // --- Grid polish: column widths, wrapping, frozen columns, and backend-grouped queries ---
  const wrapCells = viewProps.wrapCells === true;
  const frozenColumns = normalizeFrozenColumns(viewProps.frozenColumns);
  const persistedColumnWidths = React.useMemo(
    () => normalizeColumnWidths(viewProps.columnWidths),
    [viewProps.columnWidths],
  );
  const [draftColumnWidths, setDraftColumnWidths] = React.useState<Record<string, number> | null>(null);
  const activeColumnWidths = draftColumnWidths ?? persistedColumnWidths;

  const explicitGroupByFieldId = React.useMemo(() => {
    if (viewType !== "grid" && viewType !== "list") return null;
    const raw = typeof viewProps.groupByFieldId === "string" ? viewProps.groupByFieldId : null;
    if (!raw || !table) return null;
    const match = table.fields.find((f) => f.id === raw && BOARD_GROUPABLE_TYPES.has(f.type));
    return match ? match.id : null;
  }, [viewType, viewProps.groupByFieldId, table]);

  const hideEmptyGroups = viewProps.hideEmptyGroups === true;
  const groupOrderList = React.useMemo(
    () => (Array.isArray(viewProps.groupOrder) ? viewProps.groupOrder.filter((k): k is string => typeof k === "string") : []),
    [viewProps.groupOrder],
  );

  const [groupsData, setGroupsData] = React.useState<TableGroupsResponse | null>(null);
  const [loadingGroupKey, setLoadingGroupKey] = React.useState<string | null>(null);
  const [collapsedGroups, setCollapsedGroups] = React.useState<Record<string, boolean>>({});
  const groupsReqSeqRef = React.useRef(0);

  const loadGroups = React.useCallback(async () => {
    if (!tableBlockId || !explicitGroupByFieldId) {
      setGroupsData(null);
      return;
    }
    const seq = ++groupsReqSeqRef.current;
    try {
      const res = await tableService.queryGroups(tableBlockId, {
        viewId: viewId || undefined,
        groupByFieldId: explicitGroupByFieldId,
        filter: shownQuery ? shownQuery.filter : undefined,
        orderBy: shownQuery ? shownQuery.orderBy : undefined,
        hideEmptyGroups,
        groupOrder: groupOrderList,
        perGroupLimit: 25,
      });
      if (seq === groupsReqSeqRef.current) setGroupsData(res);
    } catch (reason) {
      if (seq === groupsReqSeqRef.current) {
        setError(reason instanceof Error ? reason.message : "Failed to load table groups");
      }
    }
  }, [tableBlockId, viewId, explicitGroupByFieldId, shownQuery, hideEmptyGroups, groupOrderList]);

  React.useEffect(() => {
    void loadGroups();
  }, [loadGroups, table?.syncedAt]);

  // For grouped views of tables not kept locally, subscribe via Backend.LiveQueries so remote
  // row/cell writes update group counts and rows in realtime.
  const liveGroupsKey =
    table && !table.local && tableBlockId && explicitGroupByFieldId
      ? JSON.stringify([tableBlockId, viewId, explicitGroupByFieldId, shownQuery, hideEmptyGroups, groupOrderList])
      : null;

  React.useEffect(() => {
    if (!liveGroupsKey || !tableBlockId || !explicitGroupByFieldId) return;
    return liveTableGroups(
      tableBlockId,
      {
        viewId: viewId || undefined,
        groupByFieldId: explicitGroupByFieldId,
        filter: shownQuery ? shownQuery.filter : undefined,
        orderBy: shownQuery ? shownQuery.orderBy : undefined,
        hideEmptyGroups,
        groupOrder: groupOrderList,
        perGroupLimit: 25,
      },
      (result) => {
        setGroupsData((cur) => {
          if (!cur || cur.groupByFieldId !== result.groupByFieldId) return result;
          const byId = <T extends { id: string }>(a: readonly T[], b: readonly T[]) =>
            Array.from(new Map([...a, ...b].map((item) => [item.id, item])).values());
          const prevByKey = new Map(cur.groups.map((g) => [g.key, g]));
          const groups = result.groups.map((incoming) => {
            const prev = prevByKey.get(incoming.key);
            if (!prev || prev.rows.length <= incoming.rows.length || !incoming.page.hasMore) return incoming;
            const seen = new Set(incoming.rows.map((r) => r.id));
            const extra = prev.rows.slice(incoming.rows.length).filter((r) => !seen.has(r.id));
            return extra.length > 0 ? { ...incoming, rows: [...incoming.rows, ...extra], page: prev.page } : incoming;
          });
          const keepIds = new Set(groups.flatMap((g) => g.rows.map((r) => r.id)));
          const incomingKeys = new Set(result.values.map((v) => `${v.rowId}:${v.fieldId}`));
          const carriedValues = cur.values.filter((v) => keepIds.has(v.rowId) && !incomingKeys.has(`${v.rowId}:${v.fieldId}`));
          return {
            ...result,
            groups,
            values: [...result.values, ...carriedValues],
            actors: byId(cur.actors, result.actors),
            people: byId(cur.people, result.people),
          };
        });
      },
      (reason) => setError(reason),
    );
  }, [liveGroupsKey]);

  async function loadMoreGroup(groupKey: string): Promise<void> {
    if (!tableBlockId || !groupsData || loadingGroupKey) return;
    const group = groupsData.groups.find((g) => g.key === groupKey);
    if (!group || !group.page.hasMore || !group.page.nextCursor) return;
    setLoadingGroupKey(groupKey);
    try {
      const next = await tableService.queryRows(tableBlockId, {
        viewId: viewId || undefined,
        filter: group.filter,
        orderBy: groupsData.query.orderBy,
        limit: group.page.limit,
        cursor: group.page.nextCursor,
      });
      setGroupsData((cur) => {
        if (!cur) return cur;
        const nextValues = [...cur.values, ...next.values];
        const byId = <T extends { id: string }>(a: readonly T[], b: readonly T[]) =>
          Array.from(new Map([...a, ...b].map((item) => [item.id, item])).values());
        return {
          ...cur,
          values: nextValues,
          actors: byId(cur.actors, next.actors),
          people: byId(cur.people, next.people),
          groups: cur.groups.map((g) =>
            g.key !== groupKey
              ? g
              : { ...g, rows: [...g.rows, ...next.rows], page: next.page },
          ),
        };
      });
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Failed to load more rows");
    } finally {
      setLoadingGroupKey(null);
    }
  }

  const mergedValuesByCell = React.useMemo(() => {
    if (!groupsData || !explicitGroupByFieldId) return valuesByCell;
    const map = new Map(valuesByCell);
    for (const val of groupsData.values) map.set(`${val.rowId}:${val.fieldId}`, val);
    return map;
  }, [valuesByCell, groupsData, explicitGroupByFieldId]);

  const activeGridGroups: TableGroupBucket[] | null =
    viewType === "grid" && explicitGroupByFieldId && groupsData ? groupsData.groups : null;

  const flatGridRows = React.useMemo(() => {
    if (!table) return [];
    if (!activeGridGroups) return table.rows;
    const list: TableSyncResponse["rows"] = [];
    for (const group of activeGridGroups) {
      if (!collapsedGroups[group.key]) {
        for (const row of group.rows) list.push(row);
      }
    }
    return list;
  }, [table, activeGridGroups, collapsedGroups]);

  // --- Column drag resize ---
  const startColumnResize = React.useCallback(
    (fieldId: string, startX: number, startWidth: number) => {
      const baseWidths = { ...persistedColumnWidths };
      let latest = clampColumnWidth(startWidth);
      setDraftColumnWidths({ ...baseWidths, [fieldId]: latest });

      const onMove = (event: PointerEvent) => {
        latest = clampColumnWidth(startWidth + (event.clientX - startX));
        setDraftColumnWidths({ ...baseWidths, [fieldId]: latest });
      };
      const onUp = () => {
        window.removeEventListener("pointermove", onMove);
        window.removeEventListener("pointerup", onUp);
        const nextWidths = { ...baseWidths, [fieldId]: latest };
        setDraftColumnWidths(null);
        void updateViewProps({ columnWidths: nextWidths });
      };
      window.addEventListener("pointermove", onMove);
      window.addEventListener("pointerup", onUp);
    },
    [persistedColumnWidths],
  );

  const resetColumnWidth = React.useCallback(
    (fieldId: string) => {
      if (!(fieldId in persistedColumnWidths)) return;
      const next = { ...persistedColumnWidths };
      delete next[fieldId];
      void updateViewProps({ columnWidths: next });
    },
    [persistedColumnWidths],
  );

  // --- Multi-row selection & bulk actions ---
  const canSelectRows = Boolean(data && canEditTable && viewType === "grid");
  const [selectedRowIds, setSelectedRowIds] = React.useState<Set<string>>(() => new Set());
  const [bulkBusy, setBulkBusy] = React.useState(false);
  const lastSelectedRowIndexRef = React.useRef<number | null>(null);

  React.useEffect(() => {
    setSelectedRowIds(new Set());
    lastSelectedRowIndexRef.current = null;
  }, [viewId, tableBlockId]);

  const toggleRowSelection = React.useCallback(
    (rowId: string, rowIndex: number, shiftKey: boolean) => {
      setSelectedRowIds((prev) => {
        const next = new Set(prev);
        if (shiftKey && lastSelectedRowIndexRef.current !== null) {
          const lo = Math.min(lastSelectedRowIndexRef.current, rowIndex);
          const hi = Math.max(lastSelectedRowIndexRef.current, rowIndex);
          const shouldSelect = !prev.has(rowId);
          for (let i = lo; i <= hi; i += 1) {
            const id = flatGridRows[i]?.id;
            if (!id) continue;
            if (shouldSelect) next.add(id);
            else next.delete(id);
          }
        } else if (next.has(rowId)) {
          next.delete(rowId);
        } else {
          next.add(rowId);
        }
        lastSelectedRowIndexRef.current = rowIndex;
        return next;
      });
    },
    [flatGridRows],
  );

  const allVisibleSelected = flatGridRows.length > 0 && flatGridRows.every((r) => selectedRowIds.has(r.id));
  const someVisibleSelected = selectedRowIds.size > 0 && !allVisibleSelected;

  function toggleSelectAllRows() {
    if (allVisibleSelected) {
      setSelectedRowIds(new Set());
    } else {
      setSelectedRowIds(new Set(flatGridRows.map((r) => r.id)));
    }
  }

  async function handleBulkDelete() {
    if (!data || !tableBlockId || selectedRowIds.size === 0 || bulkBusy) return;
    const ids = Array.from(selectedRowIds).filter((id) => canEditRow(id));
    if (ids.length === 0) return;
    if (!window.confirm(`Delete ${ids.length} selected row${ids.length === 1 ? "" : "s"}?`)) return;
    setBulkBusy(true);
    try {
      await runMutation(() => tableService.deleteRows(data, tableBlockId, ids));
      setSelectedRowIds(new Set());
      if (explicitGroupByFieldId) await loadGroups();
    } finally {
      setBulkBusy(false);
    }
  }

  async function handleBulkDuplicate() {
    if (!data || !tableBlockId || selectedRowIds.size === 0 || bulkBusy) return;
    const ids = Array.from(selectedRowIds);
    setBulkBusy(true);
    try {
      await runMutation(() => tableService.duplicateRows(data, tableBlockId, ids));
      setSelectedRowIds(new Set());
      if (explicitGroupByFieldId) await loadGroups();
    } finally {
      setBulkBusy(false);
    }
  }

  // --- Spreadsheet keyboard navigation & cell/range copy-paste ---
  const scrollContainerRef = React.useRef<HTMLDivElement>(null);
  const [activeCell, setActiveCell] = React.useState<GridCoord | null>(null);
  const [cellAnchor, setCellAnchor] = React.useState<GridCoord | null>(null);
  const cellRange = React.useMemo(
    () => normalizeCellRange(cellAnchor, activeCell),
    [cellAnchor, activeCell],
  );

  React.useEffect(() => {
    setActiveCell(null);
    setCellAnchor(null);
  }, [viewId, tableBlockId]);

  function focusGridCellElement(coord: GridCoord) {
    window.requestAnimationFrame(() => {
      const container = scrollContainerRef.current;
      if (!container) return;
      const el = container.querySelector<HTMLElement>(
        `[data-grid-row="${coord.rowIndex}"][data-grid-col="${coord.colIndex}"]`,
      );
      if (el) {
        el.focus({ preventScroll: false });
        el.scrollIntoView({ block: "nearest", inline: "nearest" });
      }
    });
  }

  function handleGridKeyDown(event: React.KeyboardEvent<HTMLDivElement>) {
    if (viewType !== "grid" || !table || flatGridRows.length === 0 || visibleFields.length === 0) return;
    const target = event.target as HTMLElement | null;
    const inTextControl =
      target instanceof HTMLInputElement ||
      target instanceof HTMLTextAreaElement ||
      target instanceof HTMLSelectElement;

    if (event.key === "Escape") {
      if (inTextControl && activeCell) {
        event.preventDefault();
        (target as HTMLElement).blur();
        focusGridCellElement(activeCell);
        return;
      }
      if (cellRange || selectedRowIds.size > 0) {
        event.preventDefault();
        setCellAnchor(null);
        setActiveCell(null);
        setSelectedRowIds(new Set());
      }
      return;
    }

    if (inTextControl) {
      if (event.key === "Tab" && activeCell) {
        event.preventDefault();
        (target as HTMLElement).blur();
        const next = nextGridCell(activeCell, "Tab", event.shiftKey, flatGridRows.length, visibleFields.length);
        if (next) {
          setActiveCell(next);
          setCellAnchor(next);
          focusGridCellElement(next);
        }
      }
      return;
    }

    if (!activeCell) return;

    if (["ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight", "Tab", "Home", "End"].includes(event.key)) {
      const next = nextGridCell(activeCell, event.key, event.shiftKey, flatGridRows.length, visibleFields.length);
      if (!next) return;
      event.preventDefault();
      setActiveCell(next);
      if (event.shiftKey && event.key.startsWith("Arrow")) {
        setCellAnchor((cur) => cur ?? activeCell);
      } else {
        setCellAnchor(next);
      }
      focusGridCellElement(next);
      return;
    }

    if (event.key === "Enter") {
      const container = scrollContainerRef.current;
      const cellEl = container?.querySelector<HTMLElement>(
        `[data-grid-row="${activeCell.rowIndex}"][data-grid-col="${activeCell.colIndex}"]`,
      );
      if (!cellEl) return;
      const interactive = cellEl.querySelector<HTMLElement>(
        'input, textarea, select, button, [role="textbox"]',
      );
      if (interactive) {
        event.preventDefault();
        if (interactive.getAttribute("role") === "textbox" || interactive.tagName === "BUTTON") {
          interactive.click();
        } else {
          interactive.focus();
        }
      }
      return;
    }

    if ((event.key === "Backspace" || event.key === "Delete") && data && tableBlockId && cellRange) {
      event.preventDefault();
      const edits: Array<{ rowId: string; fieldId: string; value: string | number | boolean | string[] | null }> = [];
      for (let r = cellRange.minRow; r <= cellRange.maxRow; r += 1) {
        const row = flatGridRows[r];
        if (!row || !canEditRow(row.id)) continue;
        for (let c = cellRange.minCol; c <= cellRange.maxCol; c += 1) {
          const field = visibleFields[c];
          if (!field) continue;
          const coerced = coercePastedCellValue(field, "", table.people ?? []);
          if (coerced.ok) edits.push({ rowId: row.id, fieldId: field.id, value: coerced.value });
        }
      }
      if (edits.length > 0) {
        void runCellMutation(() => tableService.setCells(data, tableBlockId, edits.map((edit) => ({ ...edit, base: shownValue(edit.rowId, edit.fieldId) })), { local: Boolean(table.local) }));
      }
    }
  }

  function handleGridCopy(event: React.ClipboardEvent<HTMLDivElement>) {
    if (!table || !cellRange) return;
    const target = event.target as HTMLElement | null;
    if (target instanceof HTMLInputElement || target instanceof HTMLTextAreaElement) {
      if ((target.selectionStart ?? 0) !== (target.selectionEnd ?? 0)) return;
    }
    const tsv = serializeRangeToTsv(flatGridRows, visibleFields, cellRange, mergedValuesByCell, {
      people: table.people ?? [],
      actors: table.actors ?? [],
      relationTitles,
    });
    if (tsv !== "") {
      event.preventDefault();
      event.clipboardData.setData("text/plain", tsv);
    }
  }

  function handleGridPaste(event: React.ClipboardEvent<HTMLDivElement>) {
    if (!data || !tableBlockId || !table || !activeCell) return;
    const target = event.target as HTMLElement | null;
    if (target instanceof HTMLInputElement || target instanceof HTMLTextAreaElement || target instanceof HTMLSelectElement) {
      return;
    }
    const raw = event.clipboardData.getData("text/plain");
    const matrix = parseTsvClipboard(raw);
    if (matrix.length === 0) return;

    event.preventDefault();
    const startRow = cellRange ? cellRange.minRow : activeCell.rowIndex;
    const startCol = cellRange ? cellRange.minCol : activeCell.colIndex;
    const isSingleValue = matrix.length === 1 && matrix[0].length === 1;
    const edits: Array<{ rowId: string; fieldId: string; value: string | number | boolean | string[] | null }> = [];

    if (isSingleValue && cellRange && (cellRange.maxRow > cellRange.minRow || cellRange.maxCol > cellRange.minCol)) {
      const single = matrix[0][0];
      for (let r = cellRange.minRow; r <= cellRange.maxRow; r += 1) {
        const row = flatGridRows[r];
        if (!row || !canEditRow(row.id)) continue;
        for (let c = cellRange.minCol; c <= cellRange.maxCol; c += 1) {
          const field = visibleFields[c];
          if (!field) continue;
          const coerced = coercePastedCellValue(field, single, table.people ?? []);
          if (coerced.ok) edits.push({ rowId: row.id, fieldId: field.id, value: coerced.value });
        }
      }
    } else {
      for (let dr = 0; dr < matrix.length; dr += 1) {
        const row = flatGridRows[startRow + dr];
        if (!row || !canEditRow(row.id)) continue;
        for (let dc = 0; dc < matrix[dr].length; dc += 1) {
          const field = visibleFields[startCol + dc];
          if (!field) continue;
          const coerced = coercePastedCellValue(field, matrix[dr][dc], table.people ?? []);
          if (coerced.ok) edits.push({ rowId: row.id, fieldId: field.id, value: coerced.value });
        }
      }
    }

    if (edits.length > 0) {
      void runCellMutation(async () => {
        await tableService.setCells(data, tableBlockId, edits.map((edit) => ({ ...edit, base: shownValue(edit.rowId, edit.fieldId) })), { local: Boolean(table.local) });
        if (explicitGroupByFieldId) await loadGroups();
      });
    }
  }

  // --- Non-local row virtualization & horizontal column virtualization ---
  const [nonLocalScroll, setNonLocalScroll] = React.useState({ top: 0, height: 640, left: 0, width: 1200 });
  const canAddFieldCol = Boolean(canManageTable && data && tableBlockId);
  const columnLayout = React.useMemo(
    () =>
      computeGridColumnLayout(visibleFields, activeColumnWidths, frozenColumns, {
        hasGutter: true,
        hasAddField: canAddFieldCol,
      }),
    [visibleFields, activeColumnWidths, frozenColumns, canAddFieldCol],
  );

  const shouldVirtualizeNonLocalRows =
    viewType === "grid" && !table?.local && !wrapCells && !activeGridGroups && (table?.rows.length ?? 0) > 40;
  const shouldVirtualizeCols =
    viewType === "grid" && visibleFields.length - columnLayout.frozenCount > 16;

  React.useEffect(() => {
    if (!shouldVirtualizeNonLocalRows && !shouldVirtualizeCols) return;
    const container = scrollContainerRef.current;
    if (!container) return;
    let frame = 0;
    const syncScroll = () => {
      frame = 0;
      const bodyTop = bodyRef.current ? bodyRef.current.getBoundingClientRect().top : 0;
      const containerRect = container.getBoundingClientRect();
      const scrollTop = Math.max(0, containerRect.top - bodyTop);
      setNonLocalScroll((cur) => {
        const next = {
          top: scrollTop,
          height: container.clientHeight || window.innerHeight,
          left: container.scrollLeft,
          width: container.clientWidth || window.innerWidth,
        };
        if (
          Math.abs(cur.top - next.top) < 20 &&
          Math.abs(cur.left - next.left) < 40 &&
          cur.height === next.height &&
          cur.width === next.width
        ) {
          return cur;
        }
        return next;
      });
    };
    const schedule = () => {
      if (!frame) frame = requestAnimationFrame(syncScroll);
    };
    container.addEventListener("scroll", schedule, { passive: true });
    window.addEventListener("scroll", schedule, true);
    window.addEventListener("resize", schedule);
    syncScroll();
    return () => {
      if (frame) cancelAnimationFrame(frame);
      container.removeEventListener("scroll", schedule);
      window.removeEventListener("scroll", schedule, true);
      window.removeEventListener("resize", schedule);
    };
  }, [shouldVirtualizeNonLocalRows, shouldVirtualizeCols]);

  const nonLocalRowWindow = React.useMemo(() => {
    if (!shouldVirtualizeNonLocalRows || !table) return null;
    const sizes = new Array(table.rows.length).fill(tableRowHeight);
    return computeVirtualWindow(nonLocalScroll.top, nonLocalScroll.height, sizes, 15);
  }, [shouldVirtualizeNonLocalRows, table, nonLocalScroll.top, nonLocalScroll.height]);

  const colWindow = React.useMemo(() => {
    if (!shouldVirtualizeCols) return null;
    const unfrozenSizes = columnLayout.widths.slice(columnLayout.frozenCount);
    const viewportW = Math.max(200, nonLocalScroll.width - columnLayout.totalFrozenWidth);
    return computeVirtualWindow(nonLocalScroll.left, viewportW, unfrozenSizes, 3);
  }, [shouldVirtualizeCols, columnLayout.widths, columnLayout.frozenCount, columnLayout.totalFrozenWidth, nonLocalScroll.left, nonLocalScroll.width]);

  const renderedFieldIndices = React.useMemo(() => {
    const indices: number[] = [];
    for (let i = 0; i < columnLayout.frozenCount; i += 1) indices.push(i);
    if (colWindow) {
      for (let i = colWindow.start; i < colWindow.end; i += 1) {
        indices.push(columnLayout.frozenCount + i);
      }
    } else {
      for (let i = columnLayout.frozenCount; i < visibleFields.length; i += 1) indices.push(i);
    }
    return indices;
  }, [columnLayout.frozenCount, colWindow, visibleFields.length]);

  const effectiveGridTemplateColumns = React.useMemo(() => {
    if (!colWindow) return columnLayout.gridTemplateColumns;
    const parts: string[] = [`${SELECTION_COLUMN_WIDTH}px`];
    for (let i = 0; i < columnLayout.frozenCount; i += 1) parts.push(`${columnLayout.widths[i]}px`);
    if (colWindow.padStart > 0) parts.push(`${colWindow.padStart}px`);
    for (let i = colWindow.start; i < colWindow.end; i += 1) {
      parts.push(`${columnLayout.widths[columnLayout.frozenCount + i]}px`);
    }
    if (colWindow.padEnd > 0) parts.push(`${colWindow.padEnd}px`);
    if (canAddFieldCol) parts.push("36px");
    return parts.join(" ");
  }, [colWindow, columnLayout, canAddFieldCol]);

  // Of the rows loaded, those on screen and a few around them (for both local and non-local tables).
  const shownRows = table?.local
    ? {
        start: Math.min(table.rows.length, Math.max(0, onScreen.first - 15 - table.local.offset)),
        end: Math.min(table.rows.length, Math.max(0, onScreen.last + 15 - table.local.offset)),
      }
    : nonLocalRowWindow
      ? { start: nonLocalRowWindow.start, end: nonLocalRowWindow.end }
      : { start: 0, end: table?.rows.length ?? 0 };

  async function loadMoreRows(): Promise<void> {
    if (!table || loadingMoreRows || !table.page.hasMore) return;
    setLoadingMoreRows(true);
    try {
      setError(null);
      setTable(await tableService.loadMore(table));
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Failed to load more rows");
    } finally {
      setLoadingMoreRows(false);
    }
  }

  function renderGridDataRow(row: TableSyncResponse["rows"][number], flatRowIndex: number) {
    if (!table) return null;
    const isRowSelected = selectedRowIds.has(row.id);
    return (
      <div
        className="table-view-row"
        data-selected={isRowSelected ? "true" : undefined}
        data-drop-position={rowDropTarget?.rowId === row.id ? rowDropTarget.position : undefined}
        role="row"
        key={row.id}
        style={{
          "--table-view-columns": visibleFields.length,
          gridTemplateColumns: effectiveGridTemplateColumns,
        } as React.CSSProperties}
        onDragOver={(event) => {
          if (!draggedRowId || draggedRowId === row.id) return;
          event.preventDefault();
          const bounds = event.currentTarget.getBoundingClientRect();
          setRowDropTarget({ rowId: row.id, position: event.clientY < bounds.top + bounds.height / 2 ? "before" : "after" });
        }}
        onDrop={(event) => {
          event.preventDefault();
          const position = rowDropTarget?.rowId === row.id ? rowDropTarget.position : "before";
          dropRow(row.id, position);
        }}
      >
        <div
          className="table-row-gutter"
          data-frozen={columnLayout.frozenCount > 0 ? "true" : undefined}
          style={columnLayout.frozenCount > 0 ? { left: 0 } : undefined}
        >
          {canSelectRows && (
            <label className="table-row-select-wrap">
              <input
                type="checkbox"
                aria-label={`Select row ${flatRowIndex + 1}`}
                checked={isRowSelected}
                onClick={(event) => {
                  event.stopPropagation();
                  toggleRowSelection(row.id, flatRowIndex, event.shiftKey);
                }}
                onChange={() => {}}
              />
            </label>
          )}
          <button
            className="table-row-handle"
            type="button"
            draggable={!pending && canEditTable && canEditRow(row.id) && Boolean(data) && Boolean(viewId)}
            aria-label="Reorder row"
            title="Drag to reorder"
            onDragStart={(event) => {
              setDraggedRowId(row.id);
              event.dataTransfer.effectAllowed = "move";
              event.dataTransfer.setData("text/plain", row.id);
            }}
            onDragEnd={() => {
              setDraggedRowId(null);
              setRowDropTarget(null);
            }}
          >
            <AppIcon icon={appIcons.grip} size={15} />
          </button>
          {rowPagesEnabled ? (
            <PageLink
              className="table-row-open"
              aria-label="Open row"
              title="Open row"
              draggable={false}
              pageId={row.id}
              onNavigate={(pageId) => openPage(pageId, "side")}
            >
              <AppIcon icon={appIcons.open} size={14} />
            </PageLink>
          ) : (
            <button
              type="button"
              className="table-row-open"
              aria-label="View row properties"
              title="View row properties"
              onClick={() => setInspectRowId(row.id)}
            >
              <AppIcon icon={appIcons.open} size={14} />
            </button>
          )}
        </div>
        {colWindow && colWindow.padStart > 0 && (
          <span className="table-col-virtual-spacer" aria-hidden="true" />
        )}
        {renderedFieldIndices.map((colIdx) => {
          const field = visibleFields[colIdx];
          const stickyLeft = columnLayout.stickyLeft[colIdx];
          const isFrozen = stickyLeft !== null;
          const isFrozenEdge = isFrozen && colIdx === columnLayout.frozenCount - 1;
          const isActive = activeCell?.rowIndex === flatRowIndex && activeCell?.colIndex === colIdx;
          const inRange = isCellInRange(cellRange, flatRowIndex, colIdx);
          return (
            <div
              key={field.id}
              role="gridcell"
              className="table-grid-cell"
              tabIndex={isActive ? 0 : -1}
              data-grid-row={flatRowIndex}
              data-grid-col={colIdx}
              data-active={isActive ? "true" : undefined}
              data-in-range={inRange ? "true" : undefined}
              data-frozen={isFrozen ? "true" : undefined}
              data-frozen-edge={isFrozenEdge ? "true" : undefined}
              style={isFrozen ? { left: stickyLeft } : undefined}
              onMouseDown={(event) => {
                const coord = { rowIndex: flatRowIndex, colIndex: colIdx };
                setActiveCell(coord);
                if (event.shiftKey) {
                  setCellAnchor((cur) => cur ?? coord);
                } else {
                  setCellAnchor(coord);
                }
              }}
            >
              <TableCell
                key={field.id}
                data={data}
                field={field}
                canEditSchema={canEditTable}
                local={Boolean(table.local)}
                wrapCells={wrapCells}
                pending={pending || !canEditRow(row.id)}
                actors={groupsData?.actors ?? table.actors ?? []}
                people={groupsData?.people ?? table.people ?? []}
                relatedTable={relatedTableForField(field, table.fields, relatedTables)}
                relationTitles={relationTitles}
                rowId={row.id}
                value={mergedValuesByCell.get(`${row.id}:${field.id}`)}
                focusRequested={focusRowId === row.id && field.type === "title"}
                onFocusConsumed={() => setFocusRowId((current) => current === row.id ? null : current)}
                onTitleEnter={(nextTitle, previousTitle) => handleTitleEnter(row.id, nextTitle, previousTitle)}
                onMutate={runCellMutation}
              />
            </div>
          );
        })}
        {colWindow && colWindow.padEnd > 0 && (
          <span className="table-col-virtual-spacer" aria-hidden="true" />
        )}
        {canAddFieldCol && <span className="table-add-field-spacer" aria-hidden="true" />}
      </div>
    );
  }

  return (
    <div className="table-view-block">
      {title && (
        <div className="table-view-header">
          {title}
          <div ref={setHeaderActionsSlot} className="table-view-header-actions" />
          {data && tableBlockId && canEditTable && (
            <button ref={viewSettingsButtonRef} className="table-view-more" type="button" aria-label="View settings" title="View settings" disabled={pending} onClick={() => setSettingsOpen((open) => !open)}>
              <AppIcon icon={appIcons.more} size={16} />
            </button>
          )}
        </div>
      )}
      {table && (
        <ViewQueryBar
          fields={table.fields}
          people={table.people ?? []}
          locked={lockedFilter}
          defaultFilter={defaultFilter}
          filter={shownFilter}
          sort={shownSort}
          defaultSort={defaultSort}
          sortLocked={sortLocked}
          canSave={Boolean(data) && canEditTable}
          onFilterChange={setReaderFilter}
          onSortChange={(sort) => setReaderSort(JSON.stringify(sort) === JSON.stringify(defaultSort) ? null : sort)}
          onReset={() => { setReaderFilter(undefined); setReaderSort(null); }}
          onSave={saveView}
          actionsTarget={actionsTarget ?? (title ? headerActionsSlot : null)}
          extra={<>
            {searchOpen ? (
              <label className="table-view-search">
                <AppIcon icon={appIcons.search} size={14} />
                <input
                  autoFocus
                  value={searchDraft}
                  aria-label="Search"
                  onChange={(event) => setSearchDraft(event.currentTarget.value)}
                  onKeyDown={(event) => {
                    if (event.key !== "Escape") return;
                    setSearchDraft("");
                    setSearchOpen(false);
                  }}
                  onBlur={() => {
                    if (!searchDraft.trim()) setSearchOpen(false);
                  }}
                />
                {searchDraft && (
                  <button type="button" aria-label="Clear search" onMouseDown={(event) => event.preventDefault()} onClick={() => setSearchDraft("")}>
                    <AppIcon icon={appIcons.close} size={14} />
                  </button>
                )}
              </label>
            ) : (
              <button type="button" className="view-query-button" aria-label="Search" title="Search" onClick={() => setSearchOpen(true)}>
                <AppIcon icon={appIcons.search} size={14} />
              </button>
            )}
            {indexes.check &&
              (Boolean(error) ||
                table.page.hasMore ||
                (table.local ? table.local.total >= 200 : table.rows.length >= 200) ||
                (indexes.check.status === "ready" && indexes.check.check.indexes.some((i) => i.building))) && (
                <IndexIndicator check={indexes.check} onOpen={() => setIndexesOpen(true)} />
              )}
            {viewType === "html" && data && canEditTable && (
              <button
                type="button"
                className="view-query-button"
                aria-pressed={htmlEditing}
                title="Edit HTML view"
                onClick={() => setHtmlEditing((open) => !open)}
              >
                <AppIcon icon={appIcons.code} size={14} />
                <span>{htmlEditing ? "Close editor" : "Edit HTML"}</span>
              </button>
            )}
            {tableBlockId && canEditTable && data?.root.id !== tableBlockId && (
              <button type="button" className="view-query-button" title="Open the table" onClick={() => openPage(tableBlockId, "full")}>
                <AppIcon icon={appIcons.open} size={14} />
                <span>Table</span>
              </button>
            )}
          </>}
        />
      )}
      {error && (
        <div className="table-view-empty">
          <span>{error}</span>
          {data && tableBlockId && indexes.check?.status === "ready" && indexes.check.check.suggestion && (
            <button
              type="button"
              className="view-query-save"
              style={{ marginLeft: 10 }}
              onClick={() => {
                const suggestion = indexes.check?.status === "ready" ? indexes.check.check.suggestion : null;
                if (!suggestion) return;
                void tableService.createIndex(data.workspace.id, tableBlockId, suggestion).then(() => indexes.refresh());
              }}
            >
              Add suggested index
            </button>
          )}
        </div>
      )}
      {!error && table && viewType === "board" && (
        <BoardTableView
          table={table}
          rows={table.rows}
          cellMap={valuesByCell}
          visibleFields={visibleFields}
          titleField={titleField}
          canEditTable={Boolean(data) && canEditTable}
          canEditRow={(rowId) => Boolean(data) && canEditRow(rowId)}
          pending={pending}
          onOpenRow={openRow}
          onCreateRow={createRowWithCells}
          onSetCell={setLayoutCell}
          hasMore={table.page.hasMore}
          loadingMore={loadingMoreRows}
          onLoadMore={() => void loadMoreRows()}
          groupByFieldId={typeof viewProps.groupByFieldId === "string" ? viewProps.groupByFieldId : null}
          hideEmptyGroups={viewProps.hideEmptyGroups === true}
          groupOrder={groupOrderList}
          canReorderRows={Boolean(data && viewId && canEditTable && shownSort.length === 0)}
          onMoveCard={moveBoardCard}
          onReorderGroups={
            data && canEditTable ? (nextOrder) => updateViewProps({ groupOrder: nextOrder }) : undefined
          }
        />
      )}
      {!error && table && viewType === "list" && (
        <ListTableView
          table={table}
          rows={table.rows}
          cellMap={mergedValuesByCell}
          visibleFields={visibleFields}
          titleField={titleField}
          canEditTable={Boolean(data) && canEditTable}
          canEditRow={(rowId) => Boolean(data) && canEditRow(rowId)}
          pending={pending}
          onOpenRow={openRow}
          onCreateRow={async (cells, t) => {
            await createRowWithCells(cells, t);
            if (explicitGroupByFieldId) await loadGroups();
          }}
          onSetCell={setLayoutCell}
          hasMore={table.page.hasMore}
          loadingMore={loadingMoreRows}
          onLoadMore={() => void loadMoreRows()}
          groupByFieldId={explicitGroupByFieldId}
          groups={explicitGroupByFieldId ? groupsData?.groups ?? null : null}
          loadingGroupKey={loadingGroupKey}
          onLoadMoreGroup={(key) => void loadMoreGroup(key)}
        />
      )}
      {!error && table && viewType === "gallery" && (
        <GalleryTableView
          table={table}
          rows={table.rows}
          cellMap={valuesByCell}
          visibleFields={visibleFields}
          titleField={titleField}
          canEditTable={Boolean(data) && canEditTable}
          canEditRow={(rowId) => Boolean(data) && canEditRow(rowId)}
          pending={pending}
          onOpenRow={openRow}
          onCreateRow={createRowWithCells}
          onSetCell={setLayoutCell}
          hasMore={table.page.hasMore}
          loadingMore={loadingMoreRows}
          onLoadMore={() => void loadMoreRows()}
          cardSize={normalizeCardSize(viewProps.cardSize)}
        />
      )}
      {!error && table && viewType === "calendar" && (
        <CalendarTableView
          table={table}
          rows={table.rows}
          cellMap={valuesByCell}
          visibleFields={visibleFields}
          titleField={titleField}
          canEditTable={Boolean(data) && canEditTable}
          canEditRow={(rowId) => Boolean(data) && canEditRow(rowId)}
          pending={pending}
          onOpenRow={openRow}
          onCreateRow={createRowWithCells}
          onSetCell={setLayoutCell}
          hasMore={table.page.hasMore}
          loadingMore={loadingMoreRows}
          onLoadMore={() => void loadMoreRows()}
          dateFieldId={typeof viewProps.dateFieldId === "string" ? viewProps.dateFieldId : null}
          endDateFieldId={typeof viewProps.endDateFieldId === "string" ? viewProps.endDateFieldId : null}
          calendarRange={normalizeCalendarRange(viewProps.calendarRange)}
          onChangeCalendarRange={data && canEditTable ? (range) => void updateViewProps({ calendarRange: range }) : undefined}
        />
      )}
      {!error && table && viewType === "timeline" && (
        <TimelineTableView
          table={table}
          rows={table.rows}
          cellMap={valuesByCell}
          visibleFields={visibleFields}
          titleField={titleField}
          canEditTable={Boolean(data) && canEditTable}
          canEditRow={(rowId) => Boolean(data) && canEditRow(rowId)}
          pending={pending}
          onOpenRow={openRow}
          onCreateRow={createRowWithCells}
          onSetCell={setLayoutCell}
          hasMore={table.page.hasMore}
          loadingMore={loadingMoreRows}
          onLoadMore={() => void loadMoreRows()}
          dateFieldId={typeof viewProps.dateFieldId === "string" ? viewProps.dateFieldId : null}
          endDateFieldId={typeof viewProps.endDateFieldId === "string" ? viewProps.endDateFieldId : null}
          timelineScale={normalizeTimelineScale(viewProps.timelineScale)}
          timelineShowTable={viewProps.timelineShowTable !== false}
          onChangeTimelineScale={data && canEditTable ? (scale) => void updateViewProps({ timelineScale: scale }) : undefined}
          onToggleTimelineTable={data && canEditTable ? (show) => void updateViewProps({ timelineShowTable: show }) : undefined}
        />
      )}
      {!error && table && viewType === "html" && tableBlockId && (
        <div className="table-view-scroll">
          <HtmlTableView
            table={table}
            tableId={tableBlockId}
            viewId={viewId}
            viewName={block.text || "HTML view"}
            html={viewHtml}
            fieldVisibility={fieldVisibility}
            data={data}
            canEdit={canEditTable}
            canEditView={Boolean(data) && canEditTable}
            pending={pending}
            editing={htmlEditing}
            onOpenRow={rowPagesEnabled ? undefined : openRow}
            onCloseEditor={() => setHtmlEditing(false)}
            onSaveHtml={saveViewHtml}
            onLoadMore={loadMoreRows}
            onReload={reload}
          />
        </div>
      )}
      {!error && table && viewType === "grid" && table.fields.length === 0 && <div className="table-view-empty">No columns</div>}
      {!error && table && viewType === "grid" && table.fields.length > 0 && visibleFields.length === 0 && (
        <div className="table-view-empty">
          <span>No visible columns</span>
          {data && <button className="table-new-row-empty" type="button" disabled={pending || !canEditTable || creatingInlineRow} onClick={() => void startInlineRowCreation()}><AppIcon icon={appIcons.plus} />new</button>}
        </div>
      )}
      {!error && table && viewType === "grid" && visibleFields.length > 0 && (
        <div className="table-view-scroll" data-has-gutter="true" ref={scrollContainerRef}>
        <div
          className="table-view-grid"
          role="grid"
          aria-label={block.text || "Table"}
          data-windowed={table.local && !wrapCells && !activeGridGroups ? "" : undefined}
          data-wrap={wrapCells ? "true" : undefined}
          data-has-gutter="true"
          data-has-selection={canSelectRows ? "true" : undefined}
          data-selection-active={selectedRowIds.size > 0 ? "true" : undefined}
          data-has-new-row={!activeGridGroups && Boolean(data) ? "true" : undefined}
          data-can-add-field={canAddFieldCol ? "" : undefined}
          onKeyDown={handleGridKeyDown}
          onCopy={handleGridCopy}
          onPaste={handleGridPaste}
        >
          <div
            className="table-view-row table-view-head"
            role="row"
            style={{
              "--table-view-columns": visibleFields.length,
              gridTemplateColumns: effectiveGridTemplateColumns,
            } as React.CSSProperties}
          >
            <div
              className="table-row-gutter table-row-gutter-head"
              data-frozen={columnLayout.frozenCount > 0 ? "true" : undefined}
              style={columnLayout.frozenCount > 0 ? { left: 0 } : undefined}
            >
              {canSelectRows && (
                <label className="table-row-select-wrap">
                  <input
                    type="checkbox"
                    aria-label="Select all rows"
                    checked={allVisibleSelected}
                    ref={(el) => {
                      if (el) el.indeterminate = someVisibleSelected;
                    }}
                    onChange={toggleSelectAllRows}
                  />
                </label>
              )}
              <span className="table-row-gutter-spacer" aria-hidden="true" />
              <span className="table-row-gutter-spacer" aria-hidden="true" />
            </div>
            {colWindow && colWindow.padStart > 0 && (
              <span className="table-col-virtual-spacer" aria-hidden="true" />
            )}
            {renderedFieldIndices.map((colIdx) => {
              const field = visibleFields[colIdx];
              const stickyLeft = columnLayout.stickyLeft[colIdx];
              const isFrozen = stickyLeft !== null;
              const isFrozenEdge = isFrozen && colIdx === columnLayout.frozenCount - 1;
              return (
                <TableColumnHeader
                  data={data}
                  field={field}
                  fields={table.fields}
                  availableTables={table.availableTables ?? []}
                  relatedTables={relatedTables}
                  key={field.id}
                  menuOpen={openFieldId === field.id}
                  canEditSchema={!pending && canManageTable}
                  canEditView={!pending && canEditTable}
                  schemaOwnedByApp={schemaOwnedByApp}
                  dropPosition={fieldDropTarget?.fieldId === field.id ? fieldDropTarget.position : null}
                  frozen={isFrozen}
                  frozenEdge={isFrozenEdge}
                  style={isFrozen ? { left: stickyLeft } : undefined}
                  onResizeStart={canEditTable ? startColumnResize : undefined}
                  onResizeReset={canEditTable ? resetColumnWidth : undefined}
                  onClose={() => setOpenFieldId(null)}
                  onHide={field.type !== "title" ? () => {
                    setOpenFieldId(null);
                    void setVisible(field, false);
                  } : undefined}
                  onDragEnd={() => {
                    setDraggedFieldId(null);
                    setFieldDropTarget(null);
                  }}
                  onDragOver={(event) => {
                    if (!draggedFieldId || draggedFieldId === field.id) return;
                    event.preventDefault();
                    const bounds = event.currentTarget.getBoundingClientRect();
                    setFieldDropTarget({ fieldId: field.id, position: event.clientX < bounds.left + bounds.width / 2 ? "before" : "after" });
                  }}
                  onDragStart={(event) => {
                    setOpenFieldId(null);
                    setDraggedFieldId(field.id);
                    event.dataTransfer.effectAllowed = "move";
                    event.dataTransfer.setData("text/plain", field.id);
                  }}
                  onDrop={(event) => {
                    event.preventDefault();
                    const position = fieldDropTarget?.fieldId === field.id ? fieldDropTarget.position : "before";
                    dropField(field.id, position);
                  }}
                  onOpen={() => {
                    setAddingField(false);
                    setOpenFieldId(field.id);
                  }}
                  onReload={reload}
                  onReloadRelated={reloadRelatedTable}
                />
              );
            })}
            {colWindow && colWindow.padEnd > 0 && (
              <span className="table-col-virtual-spacer" aria-hidden="true" />
            )}
            {canAddFieldCol && (
              <AddFieldColumnHeader
                open={addingField}
                pending={pending}
                onToggle={() => {
                  setOpenFieldId(null);
                  setAddingField((open) => !open);
                }}
                onClose={() => setAddingField(false)}
                onCreate={(name, fieldType) => {
                  setAddingField(false);
                  void tableService
                    .createField(data!, tableBlockId!, fieldType, name, defaultFieldConfig(fieldType))
                    .then(() => reload())
                    .catch((reason) => setError(errorMessage(reason)));
                }}
              />
            )}
          </div>
          <div className="table-view-body" ref={bodyRef}>
            {activeGridGroups ? (
              (() => {
                let flatOffset = 0;
                return activeGridGroups.map((group) => {
                  const isCollapsed = Boolean(collapsedGroups[group.key]);
                  const groupStartIndex = flatOffset;
                  if (!isCollapsed) flatOffset += group.rows.length;
                  const initialCells =
                    explicitGroupByFieldId && group.cellValue !== null && group.cellValue !== undefined
                      ? [{ fieldId: explicitGroupByFieldId, value: group.cellValue }]
                      : [];
                  return (
                    <React.Fragment key={group.key}>
                      <div className="table-grid-group-row" role="row">
                        <div className="table-row-gutter" aria-hidden="true" />
                        <div className="table-grid-group-bar">
                          <button
                            type="button"
                            className="table-group-toggle"
                            aria-expanded={!isCollapsed}
                            onClick={() => setCollapsedGroups((cur) => ({ ...cur, [group.key]: !cur[group.key] }))}
                          >
                            <AppIcon icon={isCollapsed ? appIcons.chevronRight : appIcons.chevronDown} size={14} />
                            <span className="table-option-pill" {...colorAttributes(group.color || "gray")}>
                              {group.label}
                            </span>
                            <span className="table-group-count">{group.totalCount}</span>
                          </button>
                          {data && canEditTable && (
                            <button
                              type="button"
                              className="table-grid-group-add"
                              disabled={pending}
                              onClick={() =>
                                void createRowWithCells(initialCells).then(() => loadGroups())
                              }
                            >
                              <AppIcon icon={appIcons.plus} size={13} />
                              <span>New</span>
                            </button>
                          )}
                        </div>
                      </div>
                      {!isCollapsed && group.rows.map((row, idx) => renderGridDataRow(row, groupStartIndex + idx))}
                      {!isCollapsed && group.page.hasMore && (
                        <div className="table-grid-group-more-row">
                          <div className="table-row-gutter" aria-hidden="true" />
                          <button
                            type="button"
                            className="table-group-load-more"
                            disabled={loadingGroupKey === group.key}
                            onClick={() => void loadMoreGroup(group.key)}
                          >
                            {loadingGroupKey === group.key
                              ? "Loading…"
                              : `Load more in ${group.label} (${Math.max(0, group.totalCount - group.rows.length)} remaining)`}
                          </button>
                        </div>
                      )}
                    </React.Fragment>
                  );
                });
              })()
            ) : (
              <>
                {table.local && !wrapCells && (
                  <div aria-hidden="true" style={{ height: (table.local.offset + shownRows.start) * tableRowSpace(table.local.total) }} />
                )}
                {!table.local && nonLocalRowWindow && nonLocalRowWindow.padStart > 0 && (
                  <div aria-hidden="true" style={{ height: nonLocalRowWindow.padStart }} />
                )}
                {table.rows.slice(shownRows.start, shownRows.end).map((row, idx) => renderGridDataRow(row, shownRows.start + idx))}
                {table.local && !wrapCells && (
                  <div
                    aria-hidden="true"
                    style={{ height: Math.max(0, table.local.total - table.local.offset - shownRows.end) * tableRowSpace(table.local.total) }}
                  />
                )}
                {!table.local && nonLocalRowWindow && nonLocalRowWindow.padEnd > 0 && (
                  <div aria-hidden="true" style={{ height: nonLocalRowWindow.padEnd }} />
                )}
              </>
            )}
          </div>
          {!activeGridGroups && table.page.hasMore && (
            <button
              className="table-load-more"
              type="button"
              disabled={loadingMoreRows}
              onClick={() => void loadMoreRows()}
            >
              {loadingMoreRows ? "loading…" : "load more"}
            </button>
          )}
          {!activeGridGroups && data && (
            <div
              className="table-view-row table-new-row"
              role="row"
              style={{
                "--table-view-columns": visibleFields.length,
                gridTemplateColumns: effectiveGridTemplateColumns,
              } as React.CSSProperties}
            >
              <div className="table-row-gutter" aria-hidden="true" />
              {colWindow && colWindow.padStart > 0 && <span aria-hidden="true" />}
              {titleVisible ? renderedFieldIndices.map((colIdx) => {
                const field = visibleFields[colIdx];
                return field.type === "title" ? (
                  <input
                    className="table-new-row-title"
                    aria-label={`New ${field.name}`}
                    autoComplete="off"
                    disabled={pending || !canEditTable}
                    key={field.id}
                    placeholder={creatingInlineRow ? "creating..." : "+ new"}
                    value={inlineRowDraft}
                    onFocus={() => void startInlineRowCreation()}
                    onChange={(event) => {
                      updateInlineRowDraft(event.currentTarget.value);
                      void startInlineRowCreation();
                    }}
                    onKeyDown={(event) => {
                      if (event.key === "Enter") {
                        event.preventDefault();
                        void startInlineRowCreation();
                      }
                    }}
                  />
                ) : <span aria-hidden="true" key={field.id} />;
              }) : (
                <button className="table-new-row-trigger" type="button" disabled={pending || !canEditTable || creatingInlineRow} onClick={() => void startInlineRowCreation()}><AppIcon icon={appIcons.plus} />new</button>
              )}
              {colWindow && colWindow.padEnd > 0 && <span aria-hidden="true" />}
              {canAddFieldCol && <span className="table-add-field-spacer" aria-hidden="true" />}
            </div>
          )}
          {inlineRowError && <div className="table-inline-row-error" role="alert">{inlineRowError}</div>}
        </div>
        </div>
      )}
      {selectedRowIds.size > 0 && viewType === "grid" && (
        <div className="table-bulk-bar" role="region" aria-label="Selected row actions">
          <span className="table-bulk-count">
            {selectedRowIds.size} {selectedRowIds.size === 1 ? "row" : "rows"} selected
          </span>
          <div className="table-bulk-actions">
            <button type="button" disabled={bulkBusy || pending} onClick={() => void handleBulkDuplicate()}>
              <AppIcon icon={appIcons.plus} size={14} />
              <span>Duplicate</span>
            </button>
            <button type="button" className="is-danger" disabled={bulkBusy || pending} onClick={() => void handleBulkDelete()}>
              <AppIcon icon={appIcons.trash} size={14} />
              <span>Delete</span>
            </button>
            <button type="button" disabled={bulkBusy} onClick={() => setSelectedRowIds(new Set())}>
              Clear
            </button>
          </div>
        </div>
      )}
      {indexesOpen && data && tableBlockId && indexes.check && (
        <IndexDialog
          workspaceId={data.workspace.id}
          tableId={tableBlockId}
          fields={table?.fields ?? []}
          people={table?.people ?? []}
          check={indexes.check}
          onClose={() => setIndexesOpen(false)}
          onChanged={indexes.refresh}
          onOpenTable={() => { setIndexesOpen(false); openPage(tableBlockId, "full"); }}
        />
      )}
      {settingsOpen && data && viewId && tableBlockId && table && (
        <ViewSettings
          workspaceId={data.workspace.id}
          tableId={tableBlockId}
          viewId={viewId}
          anchorRef={settingsAnchorRef ?? viewSettingsButtonRef}
          onClose={() => setSettingsOpen(false)}
          name={block.text}
          viewType={viewType}
          viewProperties={viewProps}
          onChangeViewType={canEditTable ? changeViewType : undefined}
          onUpdateViewProperties={canEditTable ? updateViewProps : undefined}
          columns={table.fields.map((field) => ({ field, visible: fieldVisibility[field.id] ?? defaultFieldVisibility(field) }))}
          onToggleColumn={setVisible}
          onRename={onRename}
          onOpenIndexes={indexes.check ? () => setIndexesOpen(true) : undefined}
          onDelete={onDelete && (() => {
            setSettingsOpen(false);
            onDelete();
          })}
        />
      )}
      {inspectRowId && table && tableBlockId && !rowPagesEnabled && (
        <RowPropertiesPeek
          table={table}
          tableId={tableBlockId}
          rowId={inspectRowId}
          valuesByCell={valuesByCell}
          relatedTables={relatedTables}
          relationTitles={relationTitles}
          data={data}
          canEditSchema={canEditTable}
          canEditRow={Boolean(data) && canEditRow(inspectRowId)}
          pending={pending}
          onMutate={runCellMutation}
          onDeleteRow={data && canEditTable && canEditRow(inspectRowId) ? async () => {
            if (!window.confirm("Delete this row?")) return;
            await runCellMutation(() => tableService.deleteRow(data, tableBlockId, inspectRowId));
            setInspectRowId(null);
          } : undefined}
          onClose={() => setInspectRowId(null)}
        />
      )}
    </div>
  );
}

/** Lightweight side-peek showing only a row's title and properties when table row pages are disabled. */
function RowPropertiesPeek({
  table,
  tableId,
  rowId,
  valuesByCell,
  relatedTables,
  relationTitles,
  data,
  canEditSchema,
  canEditRow,
  pending,
  onMutate,
  onDeleteRow,
  onClose,
}: {
  table: TableSyncResponse;
  tableId: string;
  rowId: string;
  valuesByCell: Map<string, TableSyncResponse["values"][number]>;
  relatedTables: Record<string, TableSyncResponse>;
  relationTitles: Record<string, string>;
  data?: LocalSnapshot;
  canEditSchema: boolean;
  canEditRow: boolean;
  pending: boolean;
  onMutate: (mutation: () => Promise<void>) => Promise<Saved>;
  onDeleteRow?: () => Promise<void>;
  onClose: () => void;
}) {
  const row = table.rows.find((candidate) => candidate.id === rowId);
  const titleField = table.fields.find((field) => field.type === "title");
  const titleCell = titleField ? valuesByCell.get(`${rowId}:${titleField.id}`) : undefined;
  const storedTitle = typeof titleCell?.value === "string" ? titleCell.value : (row?.text ?? "");
  const title = useCellDraft(titleField ? { field: titleField, rowId } : null, storedTitle, (next, base) => {
    if (!data || !titleField || !canEditRow) return Promise.resolve(false);
    return onMutate(() => tableService.setCell(data, tableId, rowId, titleField.id, next || null, { local: Boolean(table.local), base: base || null }));
  });
  const [deleting, setDeleting] = React.useState(false);

  React.useEffect(() => {
    if (!row) onClose();
  }, [row, onClose]);

  if (!row) return null;

  const propertyFields = table.fields.filter((field) => field.type !== "title");

  return (
    <Modal
      backdropClassName="page-peek-backdrop"
      className="page-peek row-properties-peek"
      aria-label={storedTitle || "Row properties"}
      data-mode="side"
      onClose={onClose}
    >
      <header className="page-peek-header">
        <span className="page-peek-title">{storedTitle || "Untitled"}</span>
        <div className="page-peek-actions">
          {onDeleteRow && (
            <button
              className="page-peek-action"
              type="button"
              aria-label="Delete row"
              title="Delete row"
              disabled={pending || deleting}
              onClick={() => {
                setDeleting(true);
                void onDeleteRow().finally(() => setDeleting(false));
              }}
            >
              <AppIcon icon={appIcons.trash} size={16} />
            </button>
          )}
          <button
            autoFocus
            className="page-peek-action"
            type="button"
            aria-label="Close properties"
            title="Close"
            onClick={onClose}
          >
            <AppIcon icon={appIcons.close} size={18} />
          </button>
        </div>
      </header>
      <div className="page-peek-content">
        <div className="row-properties-peek-body">
          {titleField && (
            <input
              type="text"
              className="row-properties-peek-title"
              aria-label={titleField.name}
              placeholder="Untitled"
              disabled={pending || !canEditRow}
              value={title.draft}
              onFocus={title.begin}
              onChange={(event) => title.change(event.currentTarget.value)}
              onBlur={title.commit}
              onKeyDown={(event) => {
                if (event.key === "Enter") {
                  event.preventDefault();
                  event.currentTarget.blur();
                }
              }}
            />
          )}
          <section className="row-properties" aria-label="Row properties">
            {propertyFields.map((field) => (
              <div className="row-property" key={field.id}>
                <span className="row-property-name" title={field.name}>
                  <AppIcon icon={tablePropertyIcon(field.type)} size={16} />
                  <span>{field.name}</span>
                </span>
                <div className="row-property-value">
                  <TableCell
                    actors={table.actors ?? []}
                    people={table.people ?? []}
                    data={data}
                    field={field}
                    canEditSchema={canEditSchema}
                    local={Boolean(table.local)}
                    pending={pending || !canEditRow}
                    relatedTable={relatedTableForField(field, table.fields, relatedTables)}
                    relationTitles={relationTitles}
                    rowId={row.id}
                    value={valuesByCell.get(`${row.id}:${field.id}`)}
                    focusRequested={false}
                    onFocusConsumed={() => {}}
                    onTitleEnter={() => Promise.resolve(false)}
                    onMutate={onMutate}
                  />
                </div>
              </div>
            ))}
          </section>
          <p className="row-properties-peek-note">Row pages are disabled for this table.</p>
        </div>
      </div>
    </Modal>
  );
}

function TableCell(props: TableCellProps) {
  const { data, field, local = false, pending, people, rowId, value, onMutate } = props;
  const conflicts = useUnsentStore((state) => state.conflicts[`${rowId}:${field.id}`]);
  return (
    <>
      <TableCellValue {...props} />
      {conflicts && data && (
        <CellConflictMarker conflicts={conflicts} data={data} field={field} value={value?.value} people={people} canEdit={!pending} local={local} onMutate={onMutate} />
      )}
    </>
  );
}

type TableCellProps = {
  actors: TableSyncResponse["actors"];
  people: TableSyncResponse["people"];
  data?: LocalSnapshot;
  field: TableField;
  canEditSchema?: boolean;
  local?: boolean;
  wrapCells?: boolean;
  pending: boolean;
  relatedTable?: TableSyncResponse;
  /** Titles of related rows, by id; those missing come from `relatedTable`. */
  relationTitles?: Record<string, string>;
  rowId: string;
  value?: TableSyncResponse["values"][number];
  focusRequested: boolean;
  onFocusConsumed: () => void;
  onTitleEnter: (nextTitle: string, previousTitle: string) => Promise<boolean>;
  /** Resolves with `false` when the change wasn't taken. */
  onMutate: (mutation: () => Promise<void>) => Promise<Saved>;
};

function TableCellValue({ actors, people, data, field, canEditSchema = false, local = false, wrapCells = false, pending, relatedTable, relationTitles, rowId, value, focusRequested, onFocusConsumed, onTitleEnter, onMutate }: TableCellProps) {
  const disabled = pending || !data;
  // `base`: what the person saw when they started the edit, by default what's shown.
  const save = (nextValue: Parameters<typeof tableService.setCell>[4], base: unknown = value?.value ?? null): Promise<Saved> => {
    if (!data) return Promise.resolve(false);
    return onMutate(() => tableService.setCell(data, field.tableId, rowId, field.id, nextValue, { local, base }));
  };
  const saveText = (next: string, base: string) => save(next || null, base || null);

  if (field.type === "created_time" || field.type === "last_edited_time") {
    const date = typeof value?.value === "string" ? new Date(value.value) : null;
    return <span className="table-cell-readonly">{date && !Number.isNaN(date.valueOf()) ? new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" }).format(date) : ""}</span>;
  }

  if (field.type === "created_by") {
    const actor = actors.find((item) => item.id === value?.value);
    return <span className="table-cell-readonly">{actor?.name || "unknown user"}</span>;
  }

  if (field.type === "unique_id") {
    const unique = value?.type === "unique_id" ? value.value : null;
    return <span className="table-cell-readonly table-cell-unique-id">{unique ? `${unique.prefix ? `${unique.prefix}-` : ""}${unique.number}` : ""}</span>;
  }

  if (field.type === "title") {
    const rawValue = typeof value?.value === "string" ? value.value : "";
    return (
      <TitleCell
        disabled={disabled}
        field={field}
        rowId={rowId}
        focusRequested={focusRequested}
        value={rawValue}
        onFocusConsumed={onFocusConsumed}
        onEnter={onTitleEnter}
        onSave={saveText}
      />
    );
  }

  if (field.type === "boolean") {
    return <BooleanCell field={field} checked={value?.value === true} disabled={disabled} onSave={(next) => save(next).then(() => undefined)} />;
  }

  if (field.type === "select" || field.type === "status" || field.type === "multi_select") {
    const selected = field.type === "multi_select"
      ? (Array.isArray(value?.value) ? value.value : [])
      : (typeof value?.value === "string" ? [value.value] : []);
    return <OptionCell field={field} selected={selected} disabled={disabled} onChange={(ids) => void save(field.type === "multi_select" ? ids : ids[0] ?? null)} />;
  }

  if (field.type === "person") {
    const selected = Array.isArray(value?.value) ? value.value : [];
    return <PersonCell field={field} people={people} selected={selected} disabled={disabled} onChange={(ids) => void save(ids)} />;
  }

  if (field.type === "file") {
    const selected = Array.isArray(value?.value) ? value.value.filter((id): id is string => typeof id === "string") : [];
    return (
      <FileCell
        workspaceId={data?.workspace.id ?? null}
        field={field}
        selected={selected}
        disabled={disabled}
        onChange={(ids) => void save(ids)}
      />
    );
  }

  if (field.type === "relation") {
    const selected = Array.isArray(value?.value) ? value.value.filter((id): id is string => typeof id === "string") : [];
    return (
      <RelationCell
        field={field}
        currentRowId={rowId}
        relatedTable={relatedTable}
        titles={relationTitles}
        selected={selected}
        disabled={disabled || typeof field.config.targetTableId !== "string"}
        onChange={(next) => {
          if (data) void onMutate(() => tableService.setRelation(data, field.tableId, rowId, field.id, selected, next, { local }));
        }}
      />
    );
  }

  if (field.type === "rollup") {
    const projection = value?.type === "rollup" ? value.value : null;
    const rollup = projection?.value ?? null;
    const targetField = relatedTable?.fields.find((item) => item.id === field.config.targetFieldId);
    const aggregation = String(field.config.aggregation ?? "count");
    return <span className="table-cell-readonly">{formatRollupValue(rollup, aggregation, field.config, targetField, relatedTable)}</span>;
  }

  if (field.type === "number") {
    return <NumberCell field={field} rowId={rowId} disabled={disabled} value={typeof value?.value === "string" ? value.value : ""} onSave={saveText} />;
  }

  if (field.type === "datetime") {
    const dateValue = value?.type === "datetime" ? value.value : undefined;
    const onChangeFieldConfig = canEditSchema && data
      ? (nextConfig: Record<string, unknown>) => {
          void onMutate(() =>
            tableService.updateField(data, field.tableId, field.id, { config: nextConfig }),
          );
        }
      : undefined;
    return (
      <DateCell
        tableId={field.tableId}
        rowId={rowId}
        field={field}
        disabled={disabled}
        canEditConfig={Boolean(onChangeFieldConfig)}
        value={dateValue}
        onChange={(next) => void save(next)}
        onChangeFieldConfig={onChangeFieldConfig}
      />
    );
  }

  const rawValue = typeof value?.value === "string" ? value.value : "";
  return (
    <TextCell
      field={field}
      rowId={rowId}
      value={rawValue}
      disabled={disabled}
      wrapCells={wrapCells}
      onSave={saveText}
    />
  );
}

function TextCell({
  field,
  rowId,
  value,
  disabled,
  wrapCells = false,
  onSave,
}: {
  field: TableField;
  rowId: string;
  value: string;
  disabled: boolean;
  wrapCells?: boolean;
  onSave: (next: string, base: string) => Promise<Saved>;
}) {
  const fieldName = field.name;
  const [editing, setEditing] = React.useState(false);
  const edit = useCellDraft({ field, rowId }, value, onSave);
  const { draft } = edit;
  const canceledRef = React.useRef(false);

  function startEditing(typed?: string) {
    edit.begin();
    if (typed !== undefined) edit.change(typed);
    setEditing(true);
  }

  const parts = React.useMemo(() => tokenizePlainTextUrls(draft), [draft]);
  const hasLinks = parts.some((p) => p.kind === "link");

  function commit() {
    setEditing(false);
    if (canceledRef.current) {
      canceledRef.current = false;
      edit.cancel();
      return;
    }
    edit.commit();
  }

  if (editing && !disabled) {
    if (wrapCells) {
      return (
        <textarea
          autoFocus
          aria-label={fieldName}
          className="table-text-cell-textarea"
          rows={Math.max(2, Math.min(6, draft.split("\n").length))}
          value={draft}
          onChange={(event) => edit.change(event.currentTarget.value)}
          onBlur={commit}
          onKeyDown={(event) => {
            if (event.key === "Escape") {
              event.preventDefault();
              canceledRef.current = true;
              event.currentTarget.blur();
            } else if (event.key === "Enter" && !event.shiftKey && !event.nativeEvent.isComposing) {
              event.preventDefault();
              event.currentTarget.blur();
            }
          }}
        />
      );
    }
    return (
      <input
        autoFocus
        aria-label={fieldName}
        type="text"
        value={draft}
        onChange={(event) => edit.change(event.currentTarget.value)}
        onBlur={commit}
        onKeyDown={(event) => {
          if (event.key === "Escape") {
            event.preventDefault();
            canceledRef.current = true;
            event.currentTarget.blur();
          } else if (event.key === "Enter" && !event.nativeEvent.isComposing) {
            event.preventDefault();
            event.currentTarget.blur();
          }
        }}
      />
    );
  }

  return (
    <div
      className="table-text-cell-display"
      data-wrap={wrapCells ? "true" : undefined}
      data-empty={!draft ? "true" : undefined}
      tabIndex={disabled ? undefined : 0}
      role="textbox"
      aria-label={fieldName}
      aria-readonly={disabled || undefined}
      onClick={() => {
        if (!disabled) startEditing();
      }}
      onKeyDown={(event) => {
        if (disabled) return;
        if (event.key === "Enter" || event.key === "F2") {
          event.preventDefault();
          startEditing();
        } else if (event.key.length === 1 && !event.ctrlKey && !event.metaKey && !event.altKey) {
          startEditing(event.key);
        }
      }}
    >
      {hasLinks ? (
        parts.map((part, idx) =>
          part.kind === "link" ? (
            <a
              key={idx}
              href={part.href}
              className="table-cell-link"
              target="_blank"
              rel="noopener noreferrer"
              onClick={(event) => event.stopPropagation()}
            >
              {part.label}
            </a>
          ) : (
            <React.Fragment key={idx}>{part.value}</React.Fragment>
          ),
        )
      ) : (
        draft
      )}
    </div>
  );
}

function BooleanCell({ field, checked: serverChecked, disabled, onSave }: {
  field: TableField;
  checked: boolean;
  disabled: boolean;
  onSave: (next: boolean) => Promise<void>;
}) {
  const [optimistic, setOptimistic] = React.useState<boolean | null>(null);
  const pendingRef = React.useRef(0);
  const checked = optimistic ?? serverChecked;

  return (
    <button
      className="table-cell-checkbox"
      role="checkbox"
      aria-checked={checked}
      aria-label={field.name}
      data-state={checked ? "true" : "false"}
      type="button"
      disabled={disabled}
      onClick={() => {
        const next = !checked;
        pendingRef.current += 1;
        setOptimistic(next);
        void onSave(next).finally(() => {
          pendingRef.current -= 1;
          if (pendingRef.current === 0) setOptimistic(null);
        });
      }}
    >
      <span className="table-cell-checkbox-box" aria-hidden="true">
        {checked && (
          <svg width="11" height="11" viewBox="0 0 12 12" fill="none">
            <path d="M2.25 6.25L4.75 8.75L9.75 3.25" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" />
          </svg>
        )}
      </span>
    </button>
  );
}

function TitleCell({ disabled, field, rowId, focusRequested, value, onEnter, onFocusConsumed, onSave }: {
  disabled: boolean;
  field: TableField;
  rowId: string;
  focusRequested: boolean;
  value: string;
  onEnter: (nextTitle: string, previousTitle: string) => Promise<boolean>;
  onFocusConsumed: () => void;
  onSave: (value: string, base: string) => Promise<Saved>;
}) {
  const edit = useCellDraft({ field, rowId }, value, onSave);
  const inputRef = React.useRef<HTMLInputElement>(null);
  React.useLayoutEffect(() => {
    if (!focusRequested) return;
    const frame = window.requestAnimationFrame(() => {
      const input = inputRef.current;
      if (!input) return;
      input.focus();
      input.setSelectionRange(input.value.length, input.value.length);
      onFocusConsumed();
    });
    return () => window.cancelAnimationFrame(frame);
  }, [focusRequested, onFocusConsumed]);

  return (
    <input
      ref={inputRef}
      aria-label={field.name}
      type="text"
      value={edit.draft}
      disabled={disabled}
      onFocus={edit.begin}
      onChange={(event) => edit.change(event.currentTarget.value)}
      onBlur={edit.commit}
      onKeyDown={(event) => {
        if (event.key !== "Enter" || event.nativeEvent.isComposing) return;
        event.preventDefault();
        const typed = edit.take();
        if (typed) void edit.settle(typed, () => onEnter(typed.text, typed.base));
        else void onEnter(value, value);
      }}
    />
  );
}

function relatedTableForField(field: TableField, fields: TableField[], relatedTables: Record<string, TableSyncResponse>): TableSyncResponse | undefined {
  if (field.type === "relation" && typeof field.config.targetTableId === "string") {
    return relatedTables[String(field.config.targetTableId)];
  }
  if (field.type !== "rollup" || typeof field.config.relationFieldId !== "string") return undefined;
  const relation = fields.find((item) => item.id === field.config.relationFieldId && item.type === "relation");
  return typeof relation?.config.targetTableId === "string" ? relatedTables[String(relation.config.targetTableId)] : undefined;
}

function formatRollupValue(value: unknown, aggregation: string, config: Record<string, unknown>, targetField?: TableField, relatedTable?: TableSyncResponse): string {
  if (value === null || value === undefined) return "";
  if (aggregation === "percent_empty" || aggregation === "percent_not_empty") {
    const number = Number(value);
    const precision = Math.max(0, Math.min(18, Number(config.precision ?? 2)));
    return Number.isFinite(number) ? new Intl.NumberFormat(undefined, { style: "percent", minimumFractionDigits: precision, maximumFractionDigits: precision }).format(number) : String(value);
  }
  if (Array.isArray(value)) return value.map((item) => formatRollupItem(item, targetField, relatedTable)).join(", ");
  if (typeof value === "object" && "start" in value) {
    const range = value as { start: unknown; end?: unknown };
    const start = formatReadonlyDate(range.start, targetField?.config);
    return range.end !== undefined && range.end !== null ? `${start} → ${formatReadonlyDate(range.end, targetField?.config)}` : start;
  }
  if (typeof value === "number" && (aggregation === "earliest" || aggregation === "latest" || targetField?.type === "datetime")) {
    return formatReadonlyDate(value, targetField?.config);
  }
  if (typeof value === "string" && rollupNumericOutputs.has(aggregation)) return formatNumberValue(value, config);
  return String(value);
}

function formatRollupItem(value: unknown, targetField?: TableField, relatedTable?: TableSyncResponse): string {
  if (typeof value === "object" && value !== null) {
    if ("start" in value) return formatRollupValue(value, "show_original", {}, targetField, relatedTable);
    if ("number" in value) {
      const unique = value as { prefix?: unknown; number: unknown };
      return `${typeof unique.prefix === "string" && unique.prefix ? `${unique.prefix}-` : ""}${String(unique.number)}`;
    }
    return JSON.stringify(value);
  }
  if (targetField?.type === "datetime" && typeof value === "number") {
    return formatReadonlyDate(value, targetField.config);
  }
  if ((targetField?.type === "select" || targetField?.type === "status" || targetField?.type === "multi_select") && typeof value === "string") {
    return targetField.options.find((option) => option.id === value)?.name ?? value;
  }
  if (targetField?.type === "person" && typeof value === "string") {
    const person = relatedTable?.people?.find((item) => item.id === value);
    return person?.name || "former member";
  }
  if (targetField?.type === "relation" && typeof value === "string") {
    const title = relatedTable?.values.find((item) => item.rowId === value && item.type === "title");
    return typeof title?.value === "string" && title.value ? title.value : value;
  }
  if (targetField?.type === "number" && typeof value === "string") return formatNumberValue(value, targetField.config);
  return String(value);
}

function formatReadonlyDate(value: unknown, fieldConfig?: Record<string, unknown>): string {
  if (typeof value === "number") {
    return formatDateCellDisplay(value, fieldConfig ?? {});
  }
  const text = String(value ?? "");
  if (!text.includes("T")) {
    const date = DateTime.fromISO(text);
    return date.isValid ? date.toLocaleString(DateTime.DATE_MED) : text;
  }

  const date = new Date(text);
  if (Number.isNaN(date.valueOf())) return text;
  return new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" }).format(date);
}

function NumberCell({ field, rowId, disabled, value, onSave }: { field: TableField; rowId: string; disabled: boolean; value: string; onSave: (next: string, base: string) => Promise<Saved> }) {
  const [editing, setEditing] = React.useState(false);
  const edit = useCellDraft({ field, rowId }, value, (next, base) => onSave(next.trim(), base));

  return (
    <input
      aria-label={field.name}
      className="table-number-cell"
      inputMode="decimal"
      disabled={disabled}
      value={editing || edit.unsaved ? edit.draft : formatNumberValue(value, field.config)}
      onFocus={() => {
        edit.begin();
        setEditing(true);
      }}
      onChange={(event) => edit.change(event.currentTarget.value)}
      onBlur={() => {
        setEditing(false);
        edit.commit();
      }}
    />
  );
}

function formatNumberValue(value: string, config: Record<string, unknown>): string {
  if (!value) return "";
  const number = Number(value);
  if (!Number.isFinite(number)) return value;
  const significantDigits = value.replace(/^[+-]?0*|\.|0+$/g, "").length;
  if (significantDigits > 15) return value;
  // Without a precision set, the digits entered.
  const digits = config.precision === undefined || config.precision === null
    ? { minimumFractionDigits: 0, maximumFractionDigits: 18 }
    : (() => {
        const precision = Math.max(0, Math.min(18, Number(config.precision)));
        return { minimumFractionDigits: precision, maximumFractionDigits: precision };
      })();
  try {
    if (config.format === "currency") return new Intl.NumberFormat(undefined, { style: "currency", currency: String(config.currency ?? "EUR"), ...digits }).format(number);
    if (config.format === "percent") return new Intl.NumberFormat(undefined, { style: "percent", ...digits }).format(number);
    return new Intl.NumberFormat(undefined, digits).format(number);
  } catch {
    return value;
  }
}

const tableRemindersCache = new Map<string, Map<string, number>>();
const tableRemindersPending = new Map<string, Promise<Map<string, number>>>();
const tableRemindersListeners = new Map<string, Set<() => void>>();

function notifyTableReminders(tableId: string) {
  const listeners = tableRemindersListeners.get(tableId);
  if (listeners) for (const fn of listeners) fn();
}

function loadTableReminders(tableId: string): Promise<Map<string, number>> {
  const cached = tableRemindersCache.get(tableId);
  if (cached) return Promise.resolve(cached);
  const inflight = tableRemindersPending.get(tableId);
  if (inflight) return inflight;
  const promise = notificationService
    .listTableReminders(tableId)
    .then((list) => {
      const map = new Map<string, number>();
      for (const item of list) {
        if (!item.firedAt) map.set(`${item.rowId}:${item.fieldId}`, item.offsetMinutes);
      }
      tableRemindersCache.set(tableId, map);
      tableRemindersPending.delete(tableId);
      notifyTableReminders(tableId);
      return map;
    })
    .catch(() => {
      tableRemindersPending.delete(tableId);
      return new Map<string, number>();
    });
  tableRemindersPending.set(tableId, promise);
  return promise;
}

function useCellReminder(tableId: string, rowId: string, fieldId: string) {
  const key = `${rowId}:${fieldId}`;
  const [, bump] = React.useReducer((n: number) => n + 1, 0);

  React.useEffect(() => {
    let set = tableRemindersListeners.get(tableId);
    if (!set) {
      set = new Set();
      tableRemindersListeners.set(tableId, set);
    }
    set.add(bump);
    void loadTableReminders(tableId);
    return () => {
      set?.delete(bump);
    };
  }, [tableId]);

  const offset = tableRemindersCache.get(tableId)?.get(key) ?? null;

  const setReminder = React.useCallback(
    async (offsetMinutes: number | null, targetAtMs: number | null) => {
      const map = new Map(tableRemindersCache.get(tableId) ?? []);
      if (offsetMinutes === null || targetAtMs === null) {
        map.delete(key);
        tableRemindersCache.set(tableId, map);
        notifyTableReminders(tableId);
        await notificationService.deleteDateReminder(tableId, rowId, fieldId).catch(() => undefined);
      } else {
        map.set(key, offsetMinutes);
        tableRemindersCache.set(tableId, map);
        notifyTableReminders(tableId);
        await notificationService
          .setDateReminder(tableId, rowId, fieldId, { offsetMinutes, targetAt: targetAtMs })
          .catch(() => undefined);
      }
    },
    [tableId, rowId, fieldId, key],
  );

  return { offset, setReminder };
}

function DateCell({
  tableId,
  rowId,
  field,
  disabled,
  canEditConfig,
  value,
  onChange,
  onChangeFieldConfig,
}: {
  tableId: string;
  rowId: string;
  field: TableField;
  disabled: boolean;
  canEditConfig: boolean;
  value?: number;
  onChange: (value: number | null) => void;
  onChangeFieldConfig?: (nextConfig: Record<string, unknown>) => void;
}) {
  const [open, setOpen] = React.useState(false);
  const ref = React.useRef<HTMLSpanElement>(null);
  const text = formatDateCellDisplay(value, field.config);
  const { offset: reminderOffset, setReminder } = useCellReminder(tableId, rowId, field.id);

  return (
    <span className="table-date-cell" ref={ref}>
      <button
        type="button"
        className="table-date-text"
        aria-label={field.name}
        aria-expanded={open}
        disabled={disabled}
        onClick={() => setOpen((current) => !current)}
      >
        <span>{text}</span>
        {reminderOffset !== null && text && (
          <span className="table-date-reminder-dot" title="Reminder set" aria-label="Reminder set">
            <AppIcon icon={appIcons.bell} size={11} />
          </span>
        )}
      </button>
      {open && (
        <TablePopover anchorRef={ref} className="date-picker-popover" onClose={() => setOpen(false)}>
          <DateTimePicker
            fieldName={field.name}
            value={value}
            fieldConfig={field.config}
            disabled={disabled}
            canEditConfig={canEditConfig}
            reminderOffset={reminderOffset}
            onChange={onChange}
            onChangeFieldConfig={onChangeFieldConfig}
            onChangeReminder={(offsetMinutes, targetAtMs) => void setReminder(offsetMinutes, targetAtMs)}
            onClose={() => setOpen(false)}
          />
        </TablePopover>
      )}
    </span>
  );
}

/** Portaled fixed-position popover for cells/headers inside a horizontally scrolling table grid. */
function TablePopover({
  anchorRef,
  className,
  align = "left",
  onClose,
  children,
}: {
  anchorRef: React.RefObject<HTMLElement | null>;
  className: string;
  align?: "left" | "right";
  onClose: () => void;
  children: React.ReactNode;
}) {
  const popoverRef = React.useRef<HTMLDivElement>(null);
  const onCloseRef = React.useRef(onClose);
  onCloseRef.current = onClose;
  const [style, setStyle] = React.useState<React.CSSProperties | undefined>(() =>
    typeof window !== "undefined" && window.matchMedia("(max-width: 760px)").matches
      ? undefined
      : { position: "fixed", visibility: "hidden" },
  );

  React.useLayoutEffect(() => {
    const update = () => {
      if (window.matchMedia("(max-width: 760px)").matches) {
        setStyle(undefined);
        return;
      }
      const anchor = anchorRef.current;
      const popover = popoverRef.current;
      if (!anchor || !popover) return;
      const rect = anchor.getBoundingClientRect();
      const popRect = popover.getBoundingClientRect();
      const margin = 8;
      let left = align === "right" ? rect.right - popRect.width : rect.left;
      left = Math.max(margin, Math.min(left, window.innerWidth - popRect.width - margin));
      let top = rect.bottom + 4;
      if (top + popRect.height > window.innerHeight - margin && rect.top - popRect.height - 4 >= margin) {
        top = rect.top - popRect.height - 4;
      }
      setStyle({ position: "fixed", top, left, right: "auto", visibility: "visible" });
    };
    update();
    window.addEventListener("resize", update);
    window.addEventListener("scroll", update, true);
    return () => {
      window.removeEventListener("resize", update);
      window.removeEventListener("scroll", update, true);
    };
  }, [anchorRef, align]);

  React.useEffect(() => {
    const handlePointerDown = (event: PointerEvent) => {
      const target = event.target as Node;
      if (anchorRef.current?.contains(target) || popoverRef.current?.contains(target)) return;
      // A popover opened from this one (a color picker) is outside of it, and closes on its own.
      if (document.querySelector(".overlay-popover")) return;
      onCloseRef.current();
    };
    window.addEventListener("pointerdown", handlePointerDown);
    return () => window.removeEventListener("pointerdown", handlePointerDown);
  }, [anchorRef]);

  return createPortal(
    <div ref={popoverRef} className={className} style={style}>
      {children}
    </div>,
    document.body,
  );
}

function OptionCell({ field, selected, disabled, onChange }: { field: TableField; selected: string[]; disabled: boolean; onChange: (ids: string[]) => void }) {
  const [open, setOpen] = React.useState(false);
  const ref = React.useRef<HTMLSpanElement>(null);
  const selectedOptions = field.options.filter((option) => selected.includes(option.id));
  const groups = field.type === "status" ? ["to_do", "in_progress", "complete"] as const : [null];

  return (
    <span className="table-option-cell" ref={ref}>
      <button type="button" disabled={disabled} aria-label={field.name} onClick={() => setOpen((current) => !current)}>
        {selectedOptions.map((option) => <span className="table-option-pill" {...colorAttributes(option.color)} key={option.id}>{option.name}</span>)}
      </button>
      {open && (
        <TablePopover anchorRef={ref} className="table-option-picker" onClose={() => setOpen(false)}>
          {field.type !== "status" && <button className="table-option-clear" type="button" onClick={() => { onChange([]); if (field.type !== "multi_select") setOpen(false); }}>clear</button>}
          {groups.map((group) => <React.Fragment key={group ?? "options"}>
            {group && <small>{group.replace("_", " ")}</small>}
            {field.options.filter((option) => group === null || option.group === group).map((option) => {
              const active = selected.includes(option.id);
              return <button className="table-option-picker-item" data-active={active} type="button" key={option.id} onClick={() => {
                if (field.type === "multi_select") onChange(active ? selected.filter((id) => id !== option.id) : [...selected, option.id]);
                else { onChange([option.id]); setOpen(false); }
              }}><span className="table-option-swatch" {...colorAttributes(option.color)}></span><span>{option.name}</span>{active && <AppIcon icon={appIcons.check} size={15} />}</button>;
            })}
          </React.Fragment>)}
        </TablePopover>
      )}
    </span>
  );
}

function FileThumbnail({ fileId, onRemove, disabled }: { fileId: string; onRemove?: () => void; disabled: boolean }) {
  const [info, setInfo] = React.useState<FileDownloadInfo | null>(null);
  const refreshedRef = React.useRef(false);

  React.useEffect(() => {
    let active = true;
    refreshedRef.current = false;
    void fileService.getFileUrl(fileId).then(
      (resolved) => active && setInfo(resolved),
      () => active && setInfo(null),
    );
    return () => {
      active = false;
    };
  }, [fileId]);

  function handleThumbError() {
    if (refreshedRef.current) return;
    refreshedRef.current = true;
    void fileService.getFileUrl(fileId, { forceRefresh: true }).then(
      (resolved) => setInfo(resolved),
      () => undefined,
    );
  }

  async function handleOpen(event: React.MouseEvent<HTMLAnchorElement>) {
    event.stopPropagation();
    event.preventDefault();
    try {
      const fresh = await fileService.getFileUrl(fileId, { forceRefresh: true });
      setInfo(fresh);
      window.open(fresh.url, "_blank", "noopener,noreferrer");
    } catch {
      if (info?.url) window.open(info.url, "_blank", "noopener,noreferrer");
    }
  }

  const isImage = Boolean(info && info.inlineSafe && info.contentType.startsWith("image/"));

  return (
    <span className="table-file-chip">
      {info ? (
        <a
          className="table-file-link"
          href={info.url}
          target="_blank"
          rel="noopener noreferrer"
          title={info.filename}
          onClick={(event) => void handleOpen(event)}
        >
          {isImage ? (
            <img
              src={info.url}
              alt={info.filename}
              style={{ width: 22, height: 22, objectFit: "cover", borderRadius: 4, display: "block" }}
              onError={handleThumbError}
            />
          ) : (
            <>
              <AppIcon icon={appIcons.page} size={14} />
              <span className="table-file-name">{info.filename}</span>
            </>
          )}
        </a>
      ) : (
        <AppIcon icon={appIcons.page} size={14} />
      )}
      {!disabled && onRemove && (
        <button
          type="button"
          className="table-option-clear"
          aria-label="Remove file"
          onClick={(event) => {
            event.stopPropagation();
            onRemove();
          }}
        >
          ×
        </button>
      )}
    </span>
  );
}

function FileCell({ workspaceId, field, selected, disabled, onChange }: {
  workspaceId: string | null;
  field: TableField;
  selected: string[];
  disabled: boolean;
  onChange: (value: string[]) => void;
}) {
  const inputRef = React.useRef<HTMLInputElement | null>(null);
  const [uploading, setUploading] = React.useState(false);
  const single = field.config.cardinality === "one";

  async function handlePick(event: React.ChangeEvent<HTMLInputElement>) {
    const file = event.currentTarget.files?.[0];
    event.currentTarget.value = "";
    if (!file || !workspaceId) return;
    setUploading(true);
    try {
      const asset = await fileService.uploadFile(workspaceId, field.tableId, file);
      const next = single ? [asset.id] : [...selected.filter((id) => id !== asset.id), asset.id];
      onChange(next);
    } finally {
      setUploading(false);
    }
  }

  return (
    <div style={{ display: "flex", alignItems: "center", gap: 6, flexWrap: "wrap", minHeight: 24 }}>
      {selected.map((fileId) => (
        <FileThumbnail
          key={fileId}
          fileId={fileId}
          disabled={disabled || uploading}
          onRemove={() => onChange(selected.filter((id) => id !== fileId))}
        />
      ))}
      {!disabled && workspaceId && (
        <>
          <input
            ref={inputRef}
            type="file"
            style={{ display: "none" }}
            onChange={(event) => void handlePick(event)}
          />
          <button
            type="button"
            className="table-option-clear"
            disabled={uploading}
            onClick={() => inputRef.current?.click()}
          >
            {uploading ? "…" : selected.length === 0 ? "+ file" : single ? "replace" : "+"}
          </button>
        </>
      )}
    </div>
  );
}

function PersonCell({ field, people, selected, disabled, onChange }: {
  field: TableField;
  people: TableSyncResponse["people"];
  selected: string[];
  disabled: boolean;
  onChange: (ids: string[]) => void;
}) {
  const [open, setOpen] = React.useState(false);
  const [query, setQuery] = React.useState("");
  const ref = React.useRef<HTMLSpanElement>(null);
  const cardinality = field.config.cardinality === "one" ? "one" : "many";
  const peopleById = new Map(people.map((person) => [person.id, person]));
  const selectedPeople = selected.map((id) => peopleById.get(id) ?? { id, name: "Former member", active: false });
  const normalizedQuery = query.trim().toLocaleLowerCase();
  const visiblePeople = people.filter((person) =>
    (person.active || selected.includes(person.id)) &&
    (!normalizedQuery || person.name.toLocaleLowerCase().includes(normalizedQuery))
  );

  return (
    <span className="table-person-cell" ref={ref}>
      <button type="button" disabled={disabled} aria-label={field.name} onClick={() => setOpen((current) => {
        if (current) setQuery("");
        return !current;
      })}>
        {selectedPeople.map((person) => (
          <span className="table-person-pill" data-inactive={!person.active || undefined} key={person.id}>
            <span className="table-person-avatar" aria-hidden="true">{personInitials(person.name)}</span>
            <span>{person.name}</span>
          </span>
        ))}
      </button>
      {open && (
        <TablePopover
          anchorRef={ref}
          className="table-person-picker"
          onClose={() => {
            setOpen(false);
            setQuery("");
          }}
        >
          <input autoFocus aria-label="Search people" placeholder="search people" value={query} onChange={(event) => setQuery(event.currentTarget.value)} />
          {selected.length > 0 && <button className="table-option-clear" type="button" onClick={() => onChange([])}>clear</button>}
          {visiblePeople.map((person) => {
            const selectedPerson = selected.includes(person.id);
            return (
              <button
                className="table-person-picker-item"
                data-active={selectedPerson}
                type="button"
                key={person.id}
                onClick={() => {
                  if (selectedPerson) {
                    onChange(selected.filter((id) => id !== person.id));
                  } else if (person.active) {
                    onChange(cardinality === "one" ? [person.id] : [...selected, person.id]);
                    if (cardinality === "one") setOpen(false);
                  }
                }}
              >
                <span className="table-person-avatar" aria-hidden="true">{personInitials(person.name)}</span>
                <span><strong>{person.name || "Former member"}</strong>{!person.active && <small>former member</small>}</span>
                {selectedPerson && <AppIcon icon={appIcons.check} size={15} />}
              </button>
            );
          })}
          {visiblePeople.length === 0 && <span className="table-person-empty">no people found</span>}
        </TablePopover>
      )}
    </span>
  );
}

/**
 * A relation cell: the titles of the related rows, and a picker that searches the related table
 * (its copy on this device when there is one) as you type.
 */
function RelationCell({ field, currentRowId, relatedTable, titles, selected, disabled, onChange }: {
  field: TableField;
  currentRowId?: string;
  relatedTable?: TableSyncResponse;
  titles?: Record<string, string>;
  selected: string[];
  disabled: boolean;
  onChange: (ids: string[]) => void;
}) {
  const [open, setOpen] = React.useState(false);
  const [query, setQuery] = React.useState("");
  const [found, setFound] = React.useState<Array<{ id: string; title: string }>>([]);
  const ref = React.useRef<HTMLSpanElement>(null);
  const targetTableId = typeof field.config.targetTableId === "string" ? field.config.targetTableId : null;
  const selfRelation = targetTableId === field.tableId;
  const one = field.config.cardinality === "one";
  const knownTitles = React.useMemo(() => {
    const known = new Map<string, string>();
    for (const item of relatedTable?.values ?? []) if (item.type === "title") known.set(item.rowId, String(item.value ?? ""));
    return known;
  }, [relatedTable]);
  const title = (id: string) => titles?.[id] ?? knownTitles.get(id) ?? found.find((row) => row.id === id)?.title ?? "";
  const visibleRows = React.useMemo(
    () => (selfRelation && currentRowId ? found.filter((row) => row.id !== currentRowId) : found),
    [currentRowId, found, selfRelation],
  );

  React.useEffect(() => {
    if (!open || !targetTableId) return;
    let active = true;
    const timer = window.setTimeout(() => {
      void tableService
        .searchRows(targetTableId, query.trim(), relatedTable?.fields ?? [])
        .then((rows) => {
          if (active) setFound(rows);
        })
        .catch(() => undefined);
    }, 120);
    return () => {
      active = false;
      window.clearTimeout(timer);
    };
  }, [open, query, relatedTable, targetTableId]);

  return (
    <span className="table-relation-cell" ref={ref}>
      <button type="button" disabled={disabled} aria-label={field.name} onClick={() => setOpen((current) => !current)}>
        {selected.map((id) => (
          <span className="table-relation-pill" key={id}>{title(id) || "untitled"}</span>
        ))}
      </button>
      {open && (
        <TablePopover
          anchorRef={ref}
          className="table-person-picker"
          onClose={() => {
            setOpen(false);
            setQuery("");
          }}
        >
          <input autoFocus aria-label="Search pages" placeholder="search pages" value={query} onChange={(event) => setQuery(event.currentTarget.value)} />
          {selected.length > 0 && <button className="table-option-clear" type="button" onClick={() => onChange([])}>clear</button>}
          {visibleRows.map((row) => {
            const chosen = selected.includes(row.id);
            return (
              <button
                className="table-relation-picker-item"
                data-active={chosen}
                type="button"
                key={row.id}
                onClick={() => {
                  if (chosen) onChange(selected.filter((id) => id !== row.id));
                  else onChange(one ? [row.id] : [...selected, row.id]);
                  if (one && !chosen) setOpen(false);
                }}
              >
                <AppIcon icon={appIcons.page} size={14} />
                <span className="table-relation-picker-title">{row.title || "untitled"}</span>
                {chosen && <AppIcon icon={appIcons.check} size={15} />}
              </button>
            );
          })}
          {visibleRows.length === 0 && <span className="table-person-empty">no pages found</span>}
        </TablePopover>
      )}
    </span>
  );
}

function personInitials(value: string): string {
  const words = value.trim().split(/\s+/).filter(Boolean);
  return (words.length > 1 ? `${firstGrapheme(words[0])}${firstGrapheme(words[1])}` : graphemes(words[0] ?? "").slice(0, 2).join("") || "?").toLocaleUpperCase();
}

/** Notion-style `+` column header at the right edge of the grid for adding a new property. */
function AddFieldColumnHeader({
  open,
  pending,
  onToggle,
  onClose,
  onCreate,
}: {
  open: boolean;
  pending: boolean;
  onToggle: () => void;
  onClose: () => void;
  onCreate: (name: string, type: UserFieldType) => void;
}) {
  const [name, setName] = React.useState("");
  const wrapRef = React.useRef<HTMLSpanElement>(null);

  React.useEffect(() => {
    if (open) setName("");
  }, [open]);

  return (
    <span className="table-add-field-header" role="columnheader" ref={wrapRef}>
      <button
        type="button"
        className="table-add-field-trigger"
        disabled={pending}
        aria-label="Add property"
        title="Add property"
        onClick={onToggle}
      >
        <AppIcon icon={appIcons.plus} size={15} />
      </button>
      {open && (
        <TablePopover anchorRef={wrapRef} className="table-column-menu table-add-field-popover" align="right" onClose={onClose}>
          <input
            autoFocus
            placeholder="Property name"
            value={name}
            disabled={pending}
            onChange={(event) => setName(event.currentTarget.value)}
            onKeyDown={(event) => {
              if (event.key === "Escape") onClose();
              if (event.key === "Enter") {
                event.preventDefault();
                onCreate(name.trim() || "Text", "text");
              }
            }}
          />
          <div className="table-add-field-type-heading">Type</div>
          <div className="table-add-field-types">
            {tableFieldTypes.map((option) => (
              <button
                key={option.type}
                type="button"
                className="table-add-field-type-item"
                disabled={pending}
                onClick={() => onCreate(name.trim() || option.label, option.type)}
              >
                <AppIcon icon={tablePropertyIcon(option.type)} size={15} />
                <span>{option.label}</span>
              </button>
            ))}
          </div>
        </TablePopover>
      )}
    </span>
  );
}

function TableColumnHeader({
  availableTables,
  data,
  field,
  fields,
  menuOpen,
  canEditSchema,
  canEditView,
  schemaOwnedByApp,
  dropPosition,
  relatedTables,
  style,
  frozen = false,
  frozenEdge = false,
  onResizeStart,
  onResizeReset,
  onClose,
  onHide,
  onDragEnd,
  onDragOver,
  onDragStart,
  onDrop,
  onOpen,
  onReload,
  onReloadRelated,
}: {
  availableTables: TableSyncResponse["availableTables"];
  data?: LocalSnapshot;
  field: TableField;
  fields: TableField[];
  menuOpen: boolean;
  canEditSchema: boolean;
  canEditView: boolean;
  schemaOwnedByApp: boolean;
  dropPosition: "before" | "after" | null;
  relatedTables: Record<string, TableSyncResponse>;
  style?: React.CSSProperties;
  frozen?: boolean;
  frozenEdge?: boolean;
  onResizeStart?: (fieldId: string, startX: number, startWidth: number) => void;
  onResizeReset?: (fieldId: string) => void;
  onClose: () => void;
  onHide?: () => void;
  onDragEnd: () => void;
  onDragOver: (event: React.DragEvent<HTMLSpanElement>) => void;
  onDragStart: (event: React.DragEvent<HTMLSpanElement>) => void;
  onDrop: (event: React.DragEvent<HTMLSpanElement>) => void;
  onOpen: () => void;
  onReload: () => Promise<void>;
  onReloadRelated: (tableId: string) => Promise<void>;
}) {
  const [name, setName] = React.useState(field.name);
  const [newOptionName, setNewOptionName] = React.useState<string | null>(null);
  const [newOptionGroup, setNewOptionGroup] = React.useState<"to_do" | "in_progress" | "complete">("to_do");
  const menuRef = React.useRef<HTMLSpanElement>(null);
  const submittedNameRef = React.useRef(field.name);
  const canOpenMenu = Boolean(data) && (canEditSchema || (canEditView && Boolean(onHide)));

  React.useEffect(() => {
    setName(field.name);
    setNewOptionName(null);
    submittedNameRef.current = field.name;
  }, [field.id, field.name]);

  async function commitName(): Promise<void> {
    if (!canEditSchema) return;
    const nextName = name.trim();
    if (!data || nextName.length === 0 || nextName === submittedNameRef.current) return;
    submittedNameRef.current = nextName;
    await tableService.updateField(data, field.tableId, field.id, { name: nextName });
    await onReload();
  }

  async function closeMenu(): Promise<void> {
    await commitName();
    onClose();
  }

  async function deleteField(): Promise<void> {
    if (!data || !canEditSchema) return;
    await tableService.deleteField(data, field.tableId, field.id);
    onClose();
    await onReload();
  }

  async function updateConfig(config: Record<string, unknown>): Promise<void> {
    if (!data || !canEditSchema) return;
    await tableService.updateField(data, field.tableId, field.id, { config });
    await onReload();
  }

  async function createInverseRelation(): Promise<void> {
    if (!data || !canEditSchema || typeof field.config.targetTableId !== "string") return;
    const targetTableId = field.config.targetTableId;
    const sourceTable = availableTables.find((table) => table.id === field.tableId);

    await tableService.createInverseRelation(
      data,
      field.tableId,
      field.id,
      field.config,
      targetTableId,
      sourceTable?.name || "Related pages",
    );

    await Promise.all([onReload(), onReloadRelated(targetTableId)]);
  }

  async function changeType(type: UserFieldType): Promise<void> {
    if (!data || !canEditSchema || type === field.type) return;
    await tableService.convertField(data, field.tableId, field.id, type, defaultFieldConfig(type));
    await onReload();
  }

  async function addOption(): Promise<void> {
    const optionName = newOptionName?.trim();
    if (!data || !canEditSchema || !optionName) return;
    setNewOptionName(null);
    await tableService.createFieldOption(data, field.tableId, field.id, optionName, "gray", field.type === "status" ? newOptionGroup : undefined);
    await onReload();
  }

  const scalarTypes: TableField["type"][] = ["text", "number", "boolean", "datetime"];
  const systemField = systemFieldTypes.has(field.type);
  const relationFieldId = typeof field.config.relationFieldId === "string" ? field.config.relationFieldId : "";
  const relationField = fields.find((item) => item.id === relationFieldId && item.type === "relation");
  const relationTargetId = relationField && typeof relationField.config.targetTableId === "string" ? relationField.config.targetTableId : "";
  const rollupTargetFields = relatedTables[relationTargetId]?.fields ?? [];
  const rollupTargetField = rollupTargetFields.find((item) => item.id === field.config.targetFieldId);
  const availableRollupAggregations = rollupAggregations(rollupTargetField?.type);
  const relationTargetTable = availableTables.find((table) => table.id === field.config.targetTableId);

  return (
    <span
      className="table-column-header"
      data-drop-position={dropPosition ?? undefined}
      data-frozen={frozen ? "true" : undefined}
      data-frozen-edge={frozenEdge ? "true" : undefined}
      style={style}
      draggable={canEditView && Boolean(data)}
      role="columnheader"
      ref={menuRef}
      onDragStart={onDragStart}
      onDragEnd={onDragEnd}
      onDragOver={onDragOver}
      onDrop={onDrop}
    >
      <button className="table-column-header-main" type="button" disabled={!canOpenMenu} onClick={menuOpen ? () => void closeMenu() : onOpen}>
        <AppIcon icon={tablePropertyIcon(field.type)} size={16} />
        <span>{field.name}</span>
      </button>
      {canEditView && onResizeStart && (
        <span
          className="table-col-resize-handle"
          role="separator"
          aria-orientation="vertical"
          aria-label={`Resize ${field.name} column`}
          onPointerDown={(event) => {
            event.preventDefault();
            event.stopPropagation();
            const width = menuRef.current?.getBoundingClientRect().width ?? 170;
            onResizeStart(field.id, event.clientX, width);
          }}
          onDoubleClick={(event) => {
            event.preventDefault();
            event.stopPropagation();
            onResizeReset?.(field.id);
          }}
        />
      )}
      {menuOpen && canOpenMenu && data && (
        <TablePopover anchorRef={menuRef} className="table-column-menu" onClose={() => void closeMenu()}>
          {canEditSchema ? (
            <>
              <div className="table-column-menu-head">
                <AppIcon icon={tablePropertyIcon(field.type)} size={15} />
                <input
                  autoFocus
                  value={name}
                  onChange={(event) => setName(event.currentTarget.value)}
                  onBlur={() => void commitName()}
                  onKeyDown={(event) => {
                    if (event.key === "Enter") {
                      event.preventDefault();
                      void closeMenu();
                    }
                    if (event.key === "Escape") void closeMenu();
                  }}
                />
              </div>
              <label className="table-setting-row">
                <span>type</span>
                <select
                  value={field.type}
                  disabled={field.type === "title" || systemField}
                  onChange={(event) => void changeType(event.currentTarget.value as UserFieldType)}
                >
                  {field.type === "title" && <option value="title">title</option>}
                  {systemField && <option value={field.type}>{systemFieldLabels[field.type]}</option>}
                  {tableFieldTypes.map((option) => (
                    <option
                      value={option.type}
                      key={option.type}
                      disabled={!scalarTypes.includes(field.type) || !scalarTypes.includes(option.type)}
                    >
                      {option.label}
                    </option>
                  ))}
                </select>
              </label>

          {field.type === "number" && (
            <div className="table-setting-group">
              <label className="table-setting-row">
                <span>format</span>
                <select value={String(field.config.format ?? "number")} onChange={(event) => {
                  const format = event.currentTarget.value;
                  const next: Record<string, unknown> = { ...field.config, format };
                  if (format === "currency" && typeof next.currency !== "string") next.currency = "EUR";
                  if (format !== "currency") delete next.currency;
                  void updateConfig(next);
                }}>
                  <option value="number">number</option>
                  <option value="percent">percent</option>
                  <option value="currency">currency</option>
                </select>
              </label>
              <label className="table-setting-row">
                <span>decimals</span>
                <input type="number" min="0" max="18" placeholder="as entered" defaultValue={field.config.precision === undefined || field.config.precision === null ? "" : Number(field.config.precision)} onBlur={(event) => void updateConfig({ ...field.config, precision: event.currentTarget.value === "" ? null : Number(event.currentTarget.value) })} />
              </label>
              {field.config.format === "currency" && (
                <label className="table-setting-row">
                  <span>currency</span>
                  <input maxLength={3} defaultValue={String(field.config.currency ?? "EUR")} onBlur={(event) => void updateConfig({ ...field.config, currency: event.currentTarget.value.trim().toUpperCase() })} />
                </label>
              )}
            </div>
          )}

          {field.type === "datetime" && (
            <div className="table-setting-group">
              <label className="table-setting-row">
                <span>date format</span>
                <select value={String(field.config.dateFormat ?? "iso")} onChange={(event) => void updateConfig({ ...field.config, dateFormat: event.currentTarget.value })}>
                  {DATE_FORMAT_OPTIONS.map((opt) => (
                    <option key={opt.value} value={opt.value}>{opt.label}</option>
                  ))}
                </select>
              </label>
              <label className="table-setting-toggle">
                <input type="checkbox" checked={field.config.includeTime === true} onChange={(event) => void updateConfig({ ...field.config, includeTime: event.currentTarget.checked })} />
                <span>include time</span>
              </label>
              <label className="table-setting-row">
                <span>time zone</span>
                <input placeholder="Etc/UTC" defaultValue={String(field.config.timeZone ?? "")} onBlur={(event) => {
                  const timeZone = event.currentTarget.value.trim();
                  if (timeZone && !DateTime.local().setZone(timeZone).isValid) {
                    event.currentTarget.setCustomValidity("Enter a valid IANA timezone");
                    event.currentTarget.reportValidity();
                    return;
                  }
                  event.currentTarget.setCustomValidity("");
                  const next = { ...field.config };
                  if (timeZone) next.timeZone = timeZone; else delete next.timeZone;
                  void updateConfig(next);
                }} />
              </label>
            </div>
          )}

          {field.type === "person" && (
            <label className="table-setting-row">
              <span>limit</span>
              <select value={String(field.config.cardinality ?? "many")} onChange={(event) => void updateConfig({ cardinality: event.currentTarget.value })}>
                <option value="many">no limit</option>
                <option value="one">one person</option>
              </select>
            </label>
          )}

          {field.type === "file" && (
            <label className="table-setting-row">
              <span>limit</span>
              <select value={String(field.config.cardinality ?? "many")} onChange={(event) => void updateConfig({ cardinality: event.currentTarget.value })}>
                <option value="many">no limit</option>
                <option value="one">one file</option>
              </select>
            </label>
          )}

          {field.type === "unique_id" && (
            <label className="table-setting-row">
              <span>prefix</span>
              <input
                maxLength={32}
                defaultValue={String(field.config.prefix ?? "")}
                onBlur={(event) => {
                  const prefix = event.currentTarget.value.trim();
                  if (!/^[\p{L}\p{N}_-]*$/u.test(prefix)) {
                    event.currentTarget.setCustomValidity("Use only letters, numbers, underscores, and hyphens");
                    event.currentTarget.reportValidity();
                    return;
                  }
                  event.currentTarget.setCustomValidity("");
                  if (prefix !== String(field.config.prefix ?? "")) void updateConfig({ prefix });
                }}
              />
            </label>
          )}

          {(field.type === "select" || field.type === "multi_select" || field.type === "status") && (
            <div className="table-option-settings">
              {field.type === "status" && (
                <label className="table-setting-row">
                  <span>default</span>
                  <select
                    value={String(field.config.defaultOptionId)}
                    onChange={(event) => void updateConfig({
                      ...field.config,
                      defaultOptionId: event.currentTarget.value,
                    })}
                  >
                    {field.options.map((option) => (
                      <option value={option.id} key={option.id}>{option.name}</option>
                    ))}
                  </select>
                </label>
              )}
              <span className="table-setting-label">options</span>
              {field.options.map((option) => (
                <div className="table-option-row" key={option.id}>
                  <input defaultValue={option.name} onBlur={(event) => {
                    const optionName = event.currentTarget.value.trim();
                    if (data && optionName && optionName !== option.name) void tableService.updateFieldOption(data, field.tableId, field.id, option.id, { name: optionName }).then(onReload);
                  }} />
                  <ColorPickerButton label={`${option.name} color`} value={option.color} onPick={(color) => {
                    if (data) void tableService.updateFieldOption(data, field.tableId, field.id, option.id, { color }).then(onReload);
                  }} />
                  {field.type === "status" && <select value={option.group ?? "to_do"} aria-label={`${option.name} group`} onChange={(event) => {
                    if (data) void tableService.updateFieldOption(data, field.tableId, field.id, option.id, { group: event.currentTarget.value as "to_do" | "in_progress" | "complete" }).then(onReload);
                  }}>
                    <option value="to_do">to do</option>
                    <option value="in_progress">in progress</option>
                    <option value="complete">complete</option>
                  </select>}
                  <button type="button" aria-label={`move ${option.name} up`} disabled={field.options[0]?.id === option.id} onClick={() => {
                    if (!data) return;
                    const index = field.options.findIndex((item) => item.id === option.id);
                    const before = field.options[index - 1]?.id;
                    if (before) void tableService.reorderFieldOption(data, field.tableId, field.id, option.id, before).then(onReload);
                  }} title="Move up"><AppIcon icon={appIcons.arrowUp} size={15} /></button>
                  <button type="button" aria-label={`move ${option.name} down`} disabled={field.options.at(-1)?.id === option.id} onClick={() => {
                    if (!data) return;
                    const index = field.options.findIndex((item) => item.id === option.id);
                    const before = field.options[index + 2]?.id ?? null;
                    void tableService.reorderFieldOption(data, field.tableId, field.id, option.id, before).then(onReload);
                  }} title="Move down"><AppIcon icon={appIcons.arrowDown} size={15} /></button>
                  <button type="button" aria-label={`delete ${option.name}`} disabled={field.type === "status" && field.config.defaultOptionId === option.id} onClick={() => {
                    if (data) void tableService.deleteFieldOption(data, field.tableId, field.id, option.id).then(onReload);
                  }} title={field.type === "status" && field.config.defaultOptionId === option.id ? "Choose another default before deleting" : "Delete option"}><AppIcon icon={appIcons.close} size={15} /></button>
                </div>
              ))}
              {newOptionName === null ? (
                <button className="table-option-add" type="button" onClick={() => setNewOptionName("")}><AppIcon icon={appIcons.plus} />option</button>
              ) : (
                <div className="table-option-new">
                  <input
                    autoFocus
                    placeholder="option name"
                    value={newOptionName}
                    onChange={(event) => setNewOptionName(event.currentTarget.value)}
                    onKeyDown={(event) => {
                      if (event.key === "Enter") {
                        event.preventDefault();
                        void addOption();
                      }
                      if (event.key === "Escape") setNewOptionName(null);
                    }}
                  />
                  {field.type === "status" && <select value={newOptionGroup} onChange={(event) => setNewOptionGroup(event.currentTarget.value as typeof newOptionGroup)}>
                    <option value="to_do">to do</option>
                    <option value="in_progress">in progress</option>
                    <option value="complete">complete</option>
                  </select>}
                  <button type="button" disabled={!newOptionName.trim()} onClick={() => void addOption()}>add</button>
                </div>
              )}
            </div>
          )}

          {field.type === "relation" && (
            <div className="table-setting-group">
              <label className="table-setting-row">
                <span>table</span>
                <select value={String(field.config.targetTableId ?? "")} onChange={(event) => {
                  const targetTableId = event.currentTarget.value;
                  const next = { ...field.config };
                  delete next.twoWayFieldId;
                  if (targetTableId) next.targetTableId = targetTableId; else delete next.targetTableId;
                  void updateConfig(next);
                }}>
                  <option value="">choose table</option>
                  {availableTables.map((table) => (
                    <option value={table.id} key={table.id}>
                      {table.name || "untitled table"}
                    </option>
                  ))}
                </select>
              </label>
              <label className="table-setting-row">
                <span>limit</span>
                <select value={String(field.config.cardinality ?? "many")} onChange={(event) => void updateConfig({ ...field.config, cardinality: event.currentTarget.value })}>
                  <option value="many">many pages</option>
                  <option value="one">one page</option>
                </select>
              </label>
              <label className="table-setting-row">
                <span>inverse</span>
                <select
                  value={String(field.config.twoWayFieldId ?? "")}
                  disabled={!field.config.targetTableId}
                  onChange={(event) => {
                    const next = { ...field.config };
                    if (event.currentTarget.value) next.twoWayFieldId = event.currentTarget.value;
                    else delete next.twoWayFieldId;
                    void updateConfig(next);
                  }}
                >
                  <option value="">one way</option>
                  {(relatedTables[String(field.config.targetTableId ?? "")]?.fields ?? [])
                    .filter((candidate) => candidate.type === "relation" && candidate.config.targetTableId === field.tableId)
                    .map((candidate) => <option value={candidate.id} key={candidate.id}>{candidate.name}</option>)}
                </select>
              </label>
              {typeof field.config.targetTableId === "string" && !field.config.twoWayFieldId && (
                <button
                  className="table-option-add"
                  type="button"
                  disabled={!canEditSchema || !data}
                  onClick={() => void createInverseRelation()}
                >
                  show on {relationTargetTable?.name || "target table"}
                </button>
              )}
            </div>
          )}

          {field.type === "rollup" && (
            <div className="table-setting-group">
              <label className="table-setting-row">
                <span>relation</span>
                <select value={relationFieldId} onChange={(event) => void updateConfig({ relationFieldId: event.currentTarget.value || undefined, aggregation: "count" })}>
                  <option value="">choose relation</option>
                  {fields.filter((item) => item.type === "relation").map((item) => <option value={item.id} key={item.id}>{item.name}</option>)}
                </select>
              </label>
              <label className="table-setting-row">
                <span>property</span>
                <select value={String(field.config.targetFieldId ?? "")} disabled={!relationFieldId} onChange={(event) => {
                  const targetFieldId = event.currentTarget.value || undefined;
                  const target = rollupTargetFields.find((item) => item.id === targetFieldId);
                  const available = rollupAggregations(target?.type);
                  const aggregation = String(field.config.aggregation ?? "count");
                  void updateConfig({ ...field.config, targetFieldId, aggregation: available.includes(aggregation) ? aggregation : "show_original" });
                }}>
                  <option value="">choose property</option>
                  {rollupTargetFields.filter((item) => item.type !== "rollup").map((item) => <option value={item.id} key={item.id}>{item.name}</option>)}
                </select>
              </label>
              <label className="table-setting-row">
                <span>calculate</span>
                <select value={String(field.config.aggregation ?? "count")} onChange={(event) => {
                  const aggregation = event.currentTarget.value;
                  const next: Record<string, unknown> = { ...field.config, aggregation };
                  if (rollupPercentageOutputs.has(aggregation)) {
                    next.format = "percent";
                    delete next.currency;
                  }
                  void updateConfig(next);
                }}>
                  {availableRollupAggregations.map((aggregation) => <option value={aggregation} key={aggregation}>{rollupAggregationLabels[aggregation]}</option>)}
                </select>
              </label>
              {rollupNumericOutputs.has(String(field.config.aggregation ?? "count")) && (
                <>
                  {!rollupPercentageOutputs.has(String(field.config.aggregation ?? "count")) && (
                    <label className="table-setting-row">
                      <span>format</span>
                      <select value={String(field.config.format ?? "number")} onChange={(event) => {
                        const format = event.currentTarget.value;
                        const next: Record<string, unknown> = { ...field.config, format };
                        if (format === "currency" && typeof next.currency !== "string") next.currency = "EUR";
                        if (format !== "currency") delete next.currency;
                        void updateConfig(next);
                      }}>
                        <option value="number">number</option>
                        <option value="percent">percent</option>
                        <option value="currency">currency</option>
                      </select>
                    </label>
                  )}
                  <label className="table-setting-row">
                    <span>decimals</span>
                    <input type="number" min="0" max="18" placeholder="as entered" defaultValue={field.config.precision === undefined || field.config.precision === null ? "" : Number(field.config.precision)} onBlur={(event) => void updateConfig({ ...field.config, precision: event.currentTarget.value === "" ? null : Number(event.currentTarget.value) })} />
                  </label>
                  {!rollupPercentageOutputs.has(String(field.config.aggregation ?? "count")) && field.config.format === "currency" && (
                    <label className="table-setting-row">
                      <span>currency</span>
                      <input maxLength={3} defaultValue={String(field.config.currency ?? "EUR")} onBlur={(event) => void updateConfig({ ...field.config, currency: event.currentTarget.value.trim().toUpperCase() })} />
                    </label>
                  )}
                </>
              )}
            </div>
          )}

            </>
          ) : (
            <div className="table-column-menu-readonly">
              <div className="table-column-menu-readonly-head">
                <AppIcon icon={tablePropertyIcon(field.type)} size={15} />
                <strong>{field.name}</strong>
              </div>
              {schemaOwnedByApp && (
                <p className="table-column-menu-readonly-note">
                  <AppIcon icon={appIcons.lock} size={12} />
                  <span>Managed by app code</span>
                </p>
              )}
            </div>
          )}

          {(onHide || (canEditSchema && field.type !== "title" && !systemField)) && (
            <div className="table-column-menu-actions">
              {onHide && (
                <button className="table-column-action" type="button" onClick={onHide}>
                  <AppIcon icon={appIcons.eyeOff} size={15} />
                  Hide in view
                </button>
              )}
              {canEditSchema && field.type !== "title" && !systemField && (
                <button className="table-column-delete" type="button" onClick={() => void deleteField()}>
                  <AppIcon icon={appIcons.trash} size={15} />
                  Delete property
                </button>
              )}
            </div>
          )}
        </TablePopover>
      )}
    </span>
  );
}

function BlockTitleEditor({
  block,
  className,
  pending,
  onChangeType,
  onDeleteBlock,
  onFocus,
}: {
  block: StoredBlock;
  className?: string;
  pending?: boolean;
  onChangeType: (block: StoredBlock, type: BlockType) => void;
  onDeleteBlock: (block: StoredBlock) => Promise<void>;
  onFocus: () => void;
}) {
  const editorStore = useEditorStoreApi();
  const blockText = useBlockText();
  const focusRequest = useEditorStore((state) => (state.focusRequest?.blockId === block.id ? state.focusRequest : null));
  const remoteCursors = useRemoteCursors(block.id);
  const [slashQuery, setSlashQuery] = React.useState<string | null>(null);
  const [slashSelectedIndex, setSlashSelectedIndex] = React.useState(0);
  const slashOptions = React.useMemo(() => (slashQuery === null ? [] : filterBlockOptions(slashQuery)), [slashQuery]);

  React.useEffect(() => {
    setSlashSelectedIndex(0);
  }, [slashQuery]);

  function handleKeyDown(event: KeyboardEvent, text: RichTextApi): boolean {
    if (slashQuery !== null) {
      if (event.key === "Enter" && !event.shiftKey) {
        const option = slashOptions[slashSelectedIndex];
        if (option) selectSlashOption(option.type, text);
        return true;
      }
      if (event.key === "ArrowDown" && !hasModifierKey(event)) {
        setSlashSelectedIndex((index) => Math.min(index + 1, Math.max(slashOptions.length - 1, 0)));
        return true;
      }
      if (event.key === "ArrowUp" && !hasModifierKey(event)) {
        setSlashSelectedIndex((index) => Math.max(index - 1, 0));
        return true;
      }
      if (event.key === "Escape") {
        setSlashQuery(null);
        return true;
      }
    }

    if (event.key === "Enter" && event.shiftKey) {
      text.insertLineBreak();
      return true;
    }
    if (event.key === "Enter") {
      if (!text.collapsed()) text.deleteSelection();
      const offset = text.caretOffset();
      if (text.text() === "" && block.type !== "text") onChangeType(block, "text");
      else if (offset === 0 && text.text() !== "") void blockText.run({ kind: "insertBefore", block });
      else void blockText.run({ kind: "split", block, offset, paragraphs: [[], []] });
      return true;
    }
    if (event.key === "Backspace" && text.text() === "") {
      const previousBlockId = previousVisibleBlockId(editorStore, block.id);
      void onDeleteBlock(block).then(() => {
        if (previousBlockId) focusBlockInput(editorStore, previousBlockId, "end");
      });
      return true;
    }
    if (event.key === "Backspace" && text.collapsed() && text.caretOffset() === 0) {
      // Like Notion: a formatted block turns into text first; text joins the block above.
      if (block.type !== "text") {
        onChangeType(block, "text");
        return true;
      }
      const previous = editorStore.getState().blocksById[previousVisibleBlockId(editorStore, block.id) ?? ""];
      if (previous && TEXT_BLOCK_TYPES.includes(previous.type) && block.children.length === 0) {
        void blockText.run({ kind: "join", block, into: previous });
      }
      return true;
    }
    if ((event.key === "ArrowUp" || event.key === "ArrowDown") && !hasModifierKey(event)) {
      const up = event.key === "ArrowUp";
      if (!text.atEdge(up ? "up" : "down")) return false;
      const target = up ? previousVisibleBlockId(editorStore, block.id) : nextVisibleBlockId(editorStore, block.id);
      if (!target) return false;
      focusBlockInput(editorStore, target, text.caretOffset());
      return true;
    }
    return false;
  }

  return (
    <div className="block-title-wrap">
      <RichTextEditor
        spans={block.textSpans}
        className={className}
        placeholder="Type something"
        disabled={pending}
        focusRequest={focusRequest}
        openLiveText={() => blockText.openLiveText(block)}
        onSave={() => void blockText.save(block.id)}
        onFocus={onFocus}
        onTextChange={(text) => setSlashQuery(text.startsWith("/") ? text.slice(1) : null)}
        onKeyDown={handleKeyDown}
        onPasteParagraphs={(paragraphs, offset) => void blockText.run({ kind: "split", block, offset, paragraphs })}
        remoteCursors={remoteCursors}
        onCursor={(cursor) => blockText.sendCursor(block.id, cursor)}
        onSearchPeople={blockText.searchPeople}
        onBlockShortcut={(shortcut: BlockShortcut) => {
          if (shortcut === block.type) return false;
          onChangeType(block, shortcut);
          focusBlockInput(editorStore, block.id, 0);
          return true;
        }}
      />
      {slashQuery !== null && (
        <BlockTypeMenu
          activeType={block.type}
          options={slashOptions}
          selectedIndex={slashSelectedIndex}
          onSelect={(type) => selectSlashOption(type)}
        />
      )}
    </div>
  );

  function selectSlashOption(type: BlockType, text?: RichTextApi): void {
    setSlashQuery(null);
    text?.clear();
    onChangeType(block, type);
    focusBlockInput(editorStore, block.id, 0);
  }
}

/** Blocks whose title is edited as rich text, so their text can be joined into. */
const TEXT_BLOCK_TYPES: BlockType[] = ["text", "heading_1", "heading_2", "heading_3", "heading_4", "bullet_list", "numbered_list", "todo", "quote", "code", "callout"];

function focusBlockInput(editorStore: EditorStoreApi, blockId: string, cursorOffset: number | "end" = "end"): void {
  editorStore.getState().requestFocus(blockId, cursorOffset);
}

function previousVisibleBlockId(editorStore: EditorStoreApi, blockId: string): string | null {
  const visibleBlocks = editorStore.getState().visibleBlocks;
  const index = visibleBlocks.findIndex((row) => row.id === blockId);
  return index > 0 ? visibleBlocks[index - 1].id : null;
}

function nextVisibleBlockId(editorStore: EditorStoreApi, blockId: string): string | null {
  const visibleBlocks = editorStore.getState().visibleBlocks;
  const index = visibleBlocks.findIndex((row) => row.id === blockId);
  return index >= 0 && index < visibleBlocks.length - 1 ? visibleBlocks[index + 1].id : null;
}

/**
 * On a phone, what the drag handle does on a computer: pressing a block that isn't being edited
 * for a moment picks it up, and it is dropped where the finger lets go. A block being edited keeps
 * the long press for selecting text.
 */
type SelectionBand = { left: number; top: number; width: number; height: number };

/**
 * Selecting blocks by dragging from beside the page's content (not between blocks, where a press
 * belongs to the text): every block the dragged band touches, with the blocks inside it; with
 * Shift added to what's selected, with Ctrl (Cmd on a Mac) taken out of it. Escape or a press elsewhere clears it; Backspace and Delete delete the blocks. Gives
 * the band to draw while dragging.
 */
function useBlockSelection(
  enabled: boolean,
  blocksRef: React.RefObject<HTMLDivElement>,
  onDeleteBlocks: (blocks: StoredBlock[]) => Promise<void>,
): SelectionBand | null {
  const editorStore = useEditorStoreApi();
  const [band, setBand] = React.useState<SelectionBand | null>(null);
  const onDeleteRef = React.useRef(onDeleteBlocks);
  onDeleteRef.current = onDeleteBlocks;

  React.useEffect(() => {
    const blocks = blocksRef.current;
    const scroller = blocks && scrollParent(blocks);
    if (!enabled || !blocks || !scroller) return;

    let start: { x: number; y: number; scrollTop: number; kept: string[]; remove: boolean } | null = null;
    let active = false;
    let pointer = { x: 0, y: 0 };
    let frame = 0;

    const clear = () => editorStore.getState().setSelectedBlocks([]);
    const hasSelection = () => Object.keys(editorStore.getState().selectedBlockIds).length > 0;

    function select() {
      if (!start || !blocks) return;
      const startY = start.y - (scroller!.scrollTop - start.scrollTop);
      const top = Math.min(startY, pointer.y);
      const bottom = Math.max(startY, pointer.y);
      const left = Math.min(start.x, pointer.x);
      const right = Math.max(start.x, pointer.x);
      setBand({ left, top, width: right - left, height: bottom - top });

      const { visibleBlocks } = editorStore.getState();
      const elements = rowElements(blocks);
      const touched: string[] = [];
      let insideDepth = -1;
      for (const row of visibleBlocks) {
        if (insideDepth >= 0 && row.depth > insideDepth) {
          touched.push(row.id);
          continue;
        }
        insideDepth = -1;
        const rect = elements.get(row.id)?.getBoundingClientRect();
        if (rect && rect.bottom > top && rect.top < bottom && rect.right > left && rect.left < right) {
          touched.push(row.id);
          insideDepth = row.depth;
        }
      }
      const touchedIds = new Set(touched);
      const selected = start.remove
        ? start.kept.filter((id) => !touchedIds.has(id))
        : [...new Set([...start.kept, ...touched])];
      editorStore.getState().setSelectedBlocks(selected);
    }

    // Near the top or bottom edge the page scrolls on, and the band with it.
    function autoScroll() {
      if (!active) return;
      const bounds = scroller!.getBoundingClientRect();
      const edge = 48;
      const step = pointer.y < bounds.top + edge ? -12 : pointer.y > bounds.bottom - edge ? 12 : 0;
      if (step) {
        scroller!.scrollTop += step;
        select();
      }
      frame = requestAnimationFrame(autoScroll);
    }

    function mouseDown(event: MouseEvent) {
      const target = event.target as HTMLElement;
      if (event.button !== 0 || !scroller!.contains(target)) {
        // A press on the selection's own controls keeps it: its handles and their menu.
        if (hasSelection() && !keepsSelection(target, editorStore, event.shiftKey)) clear();
        return;
      }
      const bounds = blocks!.getBoundingClientRect();
      const beside = event.clientX < bounds.left || event.clientX > bounds.right;
      if (!beside || target.closest("button, a, input, textarea, select, [contenteditable='true'], [role='dialog'], [role='menu']")) {
        if (hasSelection() && !keepsSelection(target, editorStore, event.shiftKey)) clear();
        return;
      }
      event.preventDefault();
      (document.activeElement as HTMLElement | null)?.blur();
      document.getSelection()?.removeAllRanges();
      // Nothing is focused now: undo still goes to this page.
      lastUsedEditor = blocks!.closest<HTMLDivElement>(".editor");
      const remove = event.ctrlKey || event.metaKey;
      const kept = event.shiftKey || remove ? Object.keys(editorStore.getState().selectedBlockIds) : [];
      if (kept.length === 0) clear();
      start = { x: event.clientX, y: event.clientY, scrollTop: scroller!.scrollTop, kept, remove };
      pointer = { x: event.clientX, y: event.clientY };
      window.addEventListener("mousemove", mouseMove);
      window.addEventListener("mouseup", mouseUp);
    }

    function mouseMove(event: MouseEvent) {
      if (!start) return;
      pointer = { x: event.clientX, y: event.clientY };
      // A few pixels first: a plain click beside the page only clears the selection.
      if (!active && Math.hypot(pointer.x - start.x, pointer.y - start.y) < 4) return;
      if (!active) {
        active = true;
        frame = requestAnimationFrame(autoScroll);
      }
      select();
    }

    function mouseUp() {
      start = null;
      active = false;
      cancelAnimationFrame(frame);
      setBand(null);
      window.removeEventListener("mousemove", mouseMove);
      window.removeEventListener("mouseup", mouseUp);
    }

    function keyDown(event: KeyboardEvent) {
      if (!hasSelection()) return;
      const target = event.target as HTMLElement | null;
      // Typing somewhere (a menu's search, a dialog) isn't about the selection.
      if (target && target !== document.body && target.closest("input, textarea, [contenteditable='true'], [role='dialog']")) return;
      if (event.key === "Escape") {
        event.preventDefault();
        clear();
      } else if (event.key === "Backspace" || event.key === "Delete") {
        event.preventDefault();
        const selected = selectedTopBlocks(editorStore);
        clear();
        void onDeleteRef.current(selected);
      }
    }

    document.addEventListener("mousedown", mouseDown);
    document.addEventListener("keydown", keyDown);
    return () => {
      mouseUp();
      document.removeEventListener("mousedown", mouseDown);
      document.removeEventListener("keydown", keyDown);
    };
  }, [enabled, blocksRef, editorStore]);

  return band;
}

/** Adds a block, with the visible blocks inside it, to the selection, or takes them out. */
function toggleSelected(editorStore: EditorStoreApi, blockId: string) {
  const { selectedBlockIds, visibleBlocks, setSelectedBlocks } = editorStore.getState();
  const index = visibleBlocks.findIndex((row) => row.id === blockId);
  if (index < 0) return;
  const ids = [blockId];
  for (let i = index + 1; i < visibleBlocks.length && visibleBlocks[i].depth > visibleBlocks[index].depth; i++) ids.push(visibleBlocks[i].id);
  const next = new Set(Object.keys(selectedBlockIds));
  const adding = !selectedBlockIds[blockId];
  for (const id of ids) {
    if (adding) next.add(id);
    else next.delete(id);
  }
  setSelectedBlocks([...next]);
}

/** Presses that keep the selection: on a selected block's handle, Shift on any handle, or in the menu. */
function keepsSelection(target: HTMLElement, editorStore: EditorStoreApi, shift: boolean): boolean {
  if (target.closest(".overlay-popover")) return true;
  if (shift && target.closest(".handle")) return true;
  const handle = target.closest(".handle");
  const row = handle?.closest<HTMLElement>("[data-block-row-id]");
  return Boolean(row && editorStore.getState().selectedBlockIds[row.dataset.blockRowId ?? ""]);
}

function useLongPressBlockDrag(
  enabled: boolean,
  blocksRef: React.RefObject<HTMLDivElement>,
  setDropTarget: (target: { id: string; position: "before" | "after" } | null) => void,
  onMove: (blocks: StoredBlock[], target: StoredBlock, position: "before" | "after") => void,
) {
  const editorStore = useEditorStoreApi();
  const onMoveRef = React.useRef(onMove);
  onMoveRef.current = onMove;

  React.useEffect(() => {
    const blocks = blocksRef.current;
    if (!enabled || !blocks) return;
    const container = blocks;

    let timer = 0;
    let start: { x: number; y: number; row: HTMLElement; blockId: string } | null = null;
    let dragging = false;
    let lastY = 0;
    let scrollFrame = 0;
    let target: { block: StoredBlock; position: "before" | "after" } | null = null;

    function reset() {
      window.clearTimeout(timer);
      cancelAnimationFrame(scrollFrame);
      start?.row.removeAttribute("data-dragging");
      if (dragging) {
        editorStore.getState().setDraggedBlocks([]);
        setDropTarget(null);
      }
      start = null;
      dragging = false;
      target = null;
    }

    function updateTarget() {
      const dragged = draggedEditorBlocks(editorStore);
      const nearest = nearestEditorDropTarget(editorStore, { currentTarget: container, clientY: lastY }, editorStore.getState().visibleBlocks);
      target = nearest && canDropOn(editorStore, nearest.block, dragged) ? nearest : null;
      setDropTarget(target ? { id: target.block.id, position: target.position } : null);
    }

    // Near the top or bottom edge, the page scrolls on under the finger.
    function autoScroll() {
      const scroller = container.closest<HTMLElement>(".content-shell");
      if (!dragging || !scroller) return;
      const bounds = scroller.getBoundingClientRect();
      const edge = 64;
      const step = lastY < bounds.top + edge ? -8 : lastY > bounds.bottom - edge ? 8 : 0;
      if (step) {
        scroller.scrollTop += step;
        updateTarget();
      }
      scrollFrame = requestAnimationFrame(autoScroll);
    }

    function pickUp() {
      if (!start) return;
      dragging = true;
      (document.activeElement as HTMLElement | null)?.blur();
      document.getSelection()?.removeAllRanges();
      start.row.setAttribute("data-dragging", "true");
      editorStore.getState().setDraggedBlocks([start.blockId]);
      navigator.vibrate?.(10);
      lastY = start.y;
      updateTarget();
      scrollFrame = requestAnimationFrame(autoScroll);
    }

    function touchStart(event: TouchEvent) {
      reset();
      if (event.touches.length !== 1) return;
      const element = event.target as HTMLElement;
      const row = element.closest<HTMLElement>("[data-block-row-id]");
      if (!row || !container.contains(row)) return;
      if (element.closest("input, textarea, select, button")) return;
      if (element.closest(".table-view-block") && !element.closest(".table-view-header")) return;
      if (row.contains(document.activeElement)) return;
      const touch = event.touches[0];
      start = { x: touch.clientX, y: touch.clientY, row, blockId: row.dataset.blockRowId! };
      timer = window.setTimeout(pickUp, 450);
    }

    function touchMove(event: TouchEvent) {
      if (!start) return;
      const touch = event.touches[0];
      if (!dragging) {
        if (Math.hypot(touch.clientX - start.x, touch.clientY - start.y) > 10) reset();
        return;
      }
      event.preventDefault();
      lastY = touch.clientY;
      updateTarget();
    }

    function touchEnd(event: TouchEvent) {
      if (!dragging) {
        reset();
        return;
      }
      // No click, so the dropped block isn't focused.
      event.preventDefault();
      const dragged = draggedEditorBlocks(editorStore);
      const drop = target;
      reset();
      if (dragged.length > 0 && drop) onMoveRef.current(dragged, drop.block, drop.position);
    }

    // The long press would select text and open the browser's menu, and it focuses the block.
    function contextMenu(event: Event) {
      if (start) event.preventDefault();
    }

    function focusIn(event: FocusEvent) {
      if (dragging) (event.target as HTMLElement).blur();
    }

    container.addEventListener("touchstart", touchStart, { passive: true });
    document.addEventListener("touchmove", touchMove, { passive: false });
    document.addEventListener("touchend", touchEnd, { passive: false });
    document.addEventListener("touchcancel", reset);
    container.addEventListener("contextmenu", contextMenu);
    container.addEventListener("focusin", focusIn);
    return () => {
      reset();
      container.removeEventListener("touchstart", touchStart);
      document.removeEventListener("touchmove", touchMove);
      document.removeEventListener("touchend", touchEnd);
      document.removeEventListener("touchcancel", reset);
      container.removeEventListener("contextmenu", contextMenu);
      container.removeEventListener("focusin", focusIn);
    };
  }, [enabled, blocksRef, editorStore, setDropTarget]);
}

/** How many rows to render: the first ones when a page opens, then more after each frame until all are. */
function useShownRows(): number {
  const shownRows = useEditorStore((state) => state.shownRows);
  const showMoreRows = useEditorStore((state) => state.showMoreRows);
  React.useEffect(() => {
    if (shownRows === Infinity) return;
    // The timeout lets the frame be painted, and waiting input be handled, before the next rows.
    let timeout = 0;
    const frame = requestAnimationFrame(() => {
      timeout = window.setTimeout(showMoreRows);
    });
    return () => {
      cancelAnimationFrame(frame);
      window.clearTimeout(timeout);
    };
  }, [shownRows, showMoreRows]);
  return shownRows;
}

function draggedEditorBlocks(editorStore: EditorStoreApi): StoredBlock[] {
  const { blocksById, draggedBlockIds } = editorStore.getState();
  return draggedBlockIds.flatMap((id) => (blocksById[id] ? [blocksById[id]] : []));
}

/** Not on one of the dragged blocks, nor inside one. */
function canDropOn(editorStore: EditorStoreApi, target: StoredBlock, dragged: StoredBlock[]): boolean {
  return dragged.length > 0 && dragged.every((block) => block.id !== target.id && !isDescendantBlock(editorStore, target.id, block.id));
}

/** The selected blocks not inside another selected one, in the page's order. */
function selectedTopBlocks(editorStore: EditorStoreApi): StoredBlock[] {
  const { blocksById, selectedBlockIds, visibleBlocks } = editorStore.getState();
  const hasSelectedAncestor = (id: string) => {
    for (let parent = blocksById[id]?.parentId; parent; parent = blocksById[parent]?.parentId) {
      if (selectedBlockIds[parent]) return true;
    }
    return false;
  };
  return visibleBlocks.flatMap((row) => (selectedBlockIds[row.id] && !hasSelectedAncestor(row.id) && blocksById[row.id] ? [blocksById[row.id]] : []));
}

/** The page's row elements by block id: looking each up on its own searches the whole page. */
function rowElements(blocks: HTMLElement): Map<string, HTMLElement> {
  const elements = new Map<string, HTMLElement>();
  for (const child of blocks.children) {
    if (child instanceof HTMLElement && child.dataset.blockRowId) elements.set(child.dataset.blockRowId, child);
  }
  return elements;
}

function nearestEditorDropTarget(
  editorStore: EditorStoreApi,
  event: { currentTarget: HTMLElement; clientY: number },
  rows: VisibleBlock[],
): { block: StoredBlock; position: "before" | "after" } | null {
  const blocksById = editorStore.getState().blocksById;
  const elements = rowElements(event.currentTarget);
  let nearest: { block: StoredBlock; position: "before" | "after"; distance: number } | null = null;

  for (const row of rows) {
    const block = blocksById[row.id];
    const element = elements.get(row.id);
    if (!block || !element) continue;

    const rect = element.getBoundingClientRect();
    const center = rect.top + rect.height / 2;
    const distance = Math.abs(event.clientY - center);
    const position = event.clientY < center ? "before" : "after";

    if (!nearest || distance < nearest.distance) nearest = { block, position, distance };
  }

  return nearest;
}

function isDescendantBlock(editorStore: EditorStoreApi, blockId: string, possibleAncestorId: string): boolean {
  const blocksById = editorStore.getState().blocksById;
  let current = blocksById[blockId];

  while (current?.parentId) {
    if (current.parentId === possibleAncestorId) return true;
    current = blocksById[current.parentId];
  }

  return false;
}

function hasModifierKey(event: KeyboardEvent): boolean {
  return event.altKey || event.ctrlKey || event.metaKey || event.shiftKey;
}

function editorName(block: StoredBlock, actor: StoredActor): string {
  if (!block.updatedBy) return "Unknown";
  if (block.updatedBy === actor.id) return `${actor.name} (${actor.email})`;
  return block.updatedBy;
}

function formatEditedAt(value: string | undefined): string {
  if (!value) return "Unknown";

  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return value;

  return new Intl.DateTimeFormat(undefined, {
    dateStyle: "medium",
    timeStyle: "short",
  }).format(date);
}

type BlockMenuFolder = {
  id: string;
  label: string;
  icon?: typeof appIcons.text;
  items: BlockMenuItem[];
};

type BlockMenuItem = {
  id: string;
  label: string;
  active?: boolean;
  danger?: boolean;
  disabled?: boolean;
  icon?: typeof appIcons.text;
  onSelect: () => void;
};

function filteredMenuFolders(query: string, folders: BlockMenuFolder[]): BlockMenuFolder[] {
  const normalizedQuery = query.trim().toLowerCase();
  if (!normalizedQuery) return folders;

  return folders.flatMap((folder) => {
    const folderMatches = folder.label.toLowerCase().includes(normalizedQuery);
    const items = folderMatches
      ? folder.items
      : folder.items.filter(
          (item) =>
            item.label.toLowerCase().includes(normalizedQuery),
        );

    return items.length > 0 ? [{ ...folder, items }] : [];
  });
}

function BlockTypeMenu({
  activeType,
  options,
  selectedIndex,
  onSelect,
}: {
  activeType: BlockType;
  options: typeof blockOptions;
  selectedIndex?: number;
  onSelect: (type: BlockType) => void;
}) {
  return (
    <div className="block-type-menu">
      {options.map((option, index) => (
        <button
          className="block-type-option"
          data-active={option.type === activeType}
          data-selected={index === selectedIndex}
          key={option.type}
          type="button"
          onMouseDown={(event) => {
            event.preventDefault();
            onSelect(option.type);
          }}
        >
          <AppIcon icon={option.icon} />
          <span>{option.label}</span>
        </button>
      ))}
      {options.length === 0 && <div className="block-type-empty">No results</div>}
    </div>
  );
}

function filterBlockOptions(query: string): typeof blockOptions {
  const normalizedQuery = query.trim().toLowerCase();
  if (!normalizedQuery) return blockOptions;

  return blockOptions.filter(
    (option) =>
      option.label.toLowerCase().includes(normalizedQuery) ||
      option.type.toLowerCase().includes(normalizedQuery),
  );
}
