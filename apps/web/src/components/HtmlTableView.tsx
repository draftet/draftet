import React from "react";
import type { LocalSnapshot } from "db-js";
import { useAppStore } from "../appStore";
import { usePageOpening } from "../pageOpening";
import {
  errorMessage,
  liveTableQuery,
  tableService,
  type TableSyncResponse,
} from "../services";
import {
  DEFAULT_HTML_TABLE_VIEW,
  TABLE_BRIDGE_SOURCE,
  formatTableFields,
  formatTableRows,
  resolveRowValues,
  resolveTableFilter,
  resolveTableOrderBy,
  tableViewDocument,
} from "../tableHtmlBridge.mjs";
import { THEME_HELP } from "./HtmlBlock";
import { cageFrameDocument } from "../htmlFrame.mjs";
import { toneOf, useWorkspaceColors } from "../workspaceColors";
import { FrameResizeHandle, appTheme, useFrameSizing, useFrameThemeSync } from "./HtmlPage";

type BridgeMessage = {
  source: string;
  id?: number;
  method?: string;
  args?: Record<string, unknown>;
};

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

const TABLE_API_HELP =
  "Use window.table.onChange(({ rows, fields, people, hasMore, canEdit }) => ...) for reactive view rows, window.table.query({ filter, orderBy, limit, cursor }) or window.table.subscribe(opts, cb) for direct table queries, and createRow / updateRow / deleteRow / openRow(id).";

/**
 * Custom HTML/JS view of a table (`viewType: "html"`), running in a zero-network sandboxed iframe
 * (`tableHtmlBridge.mjs`) with direct live table querying as the current viewer — no server
 * function required.
 */
export function HtmlTableView({
  table,
  tableId,
  viewId,
  viewName,
  html,
  fieldVisibility,
  data,
  canEdit,
  canEditView,
  pending,
  editing,
  onCloseEditor,
  onSaveHtml,
  onLoadMore,
  onReload,
  onOpenRow,
}: {
  table: TableSyncResponse;
  tableId: string;
  viewId: string;
  viewName: string;
  html: string;
  fieldVisibility: Record<string, boolean>;
  data?: LocalSnapshot;
  canEdit: boolean;
  canEditView: boolean;
  pending: boolean;
  editing: boolean;
  onCloseEditor: () => void;
  onSaveHtml: (html: string) => Promise<void>;
  onLoadMore?: () => Promise<void>;
  onReload: () => Promise<void>;
  onOpenRow?: (rowId: string) => void;
}) {
  const frame = React.useRef<HTMLIFrameElement>(null);
  const box = React.useRef<HTMLDivElement>(null);
  const auth = useAppStore((state) => state.auth);
  const openPage = usePageOpening((state) => state.openPage);
  const [runtimeError, setRuntimeError] = React.useState<string | null>(null);
  const [customHeight, setCustomHeight] = React.useState<number | null>(null);
  const [liveHeight, setLiveHeight] = React.useState<number | null>(null);

  const activeAccount = auth.accounts.find((account) => account.id === auth.activeWorkspaceUserId) ?? null;
  const user = React.useMemo(
    () =>
      auth.actorId
        ? {
            id: auth.actorId,
            name: activeAccount?.name || "",
            email: activeAccount?.email || undefined,
          }
        : null,
    [auth.actorId, activeAccount?.name, activeAccount?.email],
  );

  const effectiveHtml = html.trim() === "" ? DEFAULT_HTML_TABLE_VIEW : html;

  const [page, setPage] = React.useState<string | null>(null);
  const { height: autoHeight, ready } = useFrameSizing(frame, 180, page);
  React.useLayoutEffect(() => {
    setRuntimeError(null);
    setPage(
      cageFrameDocument(
        tableViewDocument(effectiveHtml, appTheme(box.current), {
          tableId,
          viewId,
          viewName,
          canEdit,
          user,
        }),
      ),
    );
  }, [effectiveHtml, tableId, viewId, viewName, user]);
  useFrameThemeSync(frame, box, page !== null);

  const workspaceColors = useWorkspaceColors((state) => state.colors);
  const formattedFields = React.useMemo(
    () => formatTableFields(table.fields, fieldVisibility, (color) => toneOf(color, workspaceColors)),
    [table.fields, fieldVisibility, workspaceColors],
  );
  const formattedRows = React.useMemo(
    () => formatTableRows(table.fields, table.rows, table.values, table.people ?? []),
    [table.fields, table.rows, table.values, table.people],
  );
  const people = React.useMemo(
    () => (table.people ?? []).map((p) => ({ id: p.id, name: p.name || p.id })),
    [table.people],
  );

  const statePayload = React.useMemo(
    () => ({
      rows: formattedRows,
      fields: formattedFields,
      people,
      hasMore: Boolean(table.page.hasMore),
      loading: false,
      canEdit,
    }),
    [formattedRows, formattedFields, people, table.page.hasMore, canEdit],
  );

  const latestRef = React.useRef({
    table,
    data,
    canEdit,
    formattedFields,
    people,
    statePayload,
    onLoadMore,
    onReload,
    onOpenRow,
  });
  latestRef.current = {
    table,
    data,
    canEdit,
    formattedFields,
    people,
    statePayload,
    onLoadMore,
    onReload,
    onOpenRow,
  };

  // Push live state updates into the iframe whenever rows, fields, filters, or permissions change.
  React.useEffect(() => {
    const target = frame.current?.contentWindow;
    if (!target) return;
    target.postMessage({ source: TABLE_BRIDGE_SOURCE, batch: [{ state: statePayload }] }, "*");
  }, [statePayload]);

  React.useEffect(() => {
    const subscriptions = new Map<number, { stop(): void }>();
    const wanted = new Set<number>();
    const target = () => frame.current?.contentWindow ?? null;

    let outbox: Record<string, unknown>[] = [];
    const reply = (message: Record<string, unknown>) => {
      outbox.push(message);
      if (outbox.length > 1) return;
      queueMicrotask(() => {
        const batch = outbox;
        outbox = [];
        target()?.postMessage({ source: TABLE_BRIDGE_SOURCE, batch }, "*");
      });
    };

    const applyRowWrites = async (rowId: string, values: unknown) => {
      const { table: currentTable, data: currentData, canEdit: editable } = latestRef.current;
      if (!editable || !currentData) throw new Error("You don't have permission to edit this table");
      const writes = resolveRowValues(values, currentTable.fields, currentTable.people ?? []);
      const local = Boolean(currentTable.local);
      for (const { field, value } of writes) {
        const existingCell = currentTable.values.find((v) => v.rowId === rowId && v.fieldId === field.id);
        if (field.type === "relation") {
          const previous = Array.isArray(existingCell?.value) ? existingCell.value.map(String) : [];
          await tableService.setRelation(currentData, field.tableId, rowId, field.id, previous, value as string[], { local });
        } else {
          await tableService.setCell(currentData, field.tableId, rowId, field.id, value as Parameters<typeof tableService.setCell>[4], {
            local,
            // A row the view doesn't have was just created.
            ...(currentTable.rows.some((row) => row.id === rowId) ? { base: existingCell?.value ?? null } : {}),
          });
        }
      }
    };

    async function answer(message: BridgeMessage) {
      const { id, method, args = {} } = message;
      const current = latestRef.current;

      switch (method) {
        case "ready": {
          reply({ state: current.statePayload });
          return;
        }
        case "table:query": {
          const filter = args.filter ? resolveTableFilter(args.filter, current.table.fields, current.table.people ?? []) : undefined;
          const orderBy = args.orderBy ? resolveTableOrderBy(args.orderBy, current.table.fields) : undefined;
          const limit = typeof args.limit === "number" && Number.isFinite(args.limit) ? Math.max(1, Math.min(200, Math.floor(args.limit))) : 50;
          const cursor = typeof args.cursor === "string" ? args.cursor : undefined;
          const res = await tableService.queryRows(tableId, {
            viewId,
            ...(filter && Object.keys(filter).length > 0 ? { filter } : {}),
            ...(orderBy ? { orderBy } : {}),
            limit,
            ...(cursor ? { cursor } : {}),
          });
          return reply({
            id,
            result: {
              rows: formatTableRows(current.table.fields, res.rows, res.values, current.table.people ?? []),
              fields: current.formattedFields,
              people: current.people,
              hasMore: res.page.hasMore,
              nextCursor: res.page.nextCursor,
            },
          });
        }
        case "table:subscribe": {
          if (id === undefined) return;
          const filter = args.filter ? resolveTableFilter(args.filter, current.table.fields, current.table.people ?? []) : undefined;
          const orderBy = args.orderBy ? resolveTableOrderBy(args.orderBy, current.table.fields) : undefined;
          const limit = typeof args.limit === "number" && Number.isFinite(args.limit) ? Math.max(1, Math.min(200, Math.floor(args.limit))) : 50;
          wanted.add(id);
          subscriptions.get(id)?.stop();
          const stop = liveTableQuery(
            {
              tableId,
              viewId,
              ...(filter && Object.keys(filter).length > 0 ? { filter } : {}),
              ...(orderBy ? { orderBy } : {}),
              limit,
            },
            (res) => {
              const latest = latestRef.current;
              reply({
                subscription: id,
                result: {
                  rows: formatTableRows(latest.table.fields, res.rows, res.values, latest.table.people ?? []),
                  fields: latest.formattedFields,
                  people: latest.people,
                  hasMore: res.page.hasMore,
                  nextCursor: res.page.nextCursor,
                },
              });
            },
            (reason) => {
              setRuntimeError(reason);
              reply({ subscription: id, error: reason });
            },
          );
          if (!wanted.has(id)) {
            stop();
            return;
          }
          subscriptions.set(id, { stop });
          return;
        }
        case "unsubscribe": {
          if (id !== undefined) {
            wanted.delete(id);
            subscriptions.get(id)?.stop();
            subscriptions.delete(id);
          }
          return;
        }
        case "table:loadMore": {
          if (current.onLoadMore) await current.onLoadMore();
          return reply({ id, result: { ok: true } });
        }
        case "table:createRow": {
          if (!current.canEdit || !current.data) throw new Error("You don't have permission to edit this table");
          const rowId = await tableService.createRow(current.data, tableId);
          if (args.values && typeof args.values === "object" && Object.keys(args.values as Record<string, unknown>).length > 0) {
            await applyRowWrites(rowId, args.values);
          }
          await current.onReload();
          return reply({ id, result: { id: rowId } });
        }
        case "table:updateRow": {
          if (typeof args.rowId !== "string" || !UUID_RE.test(args.rowId)) throw new Error("Invalid rowId");
          await applyRowWrites(args.rowId, args.values);
          await current.onReload();
          return reply({ id, result: { ok: true } });
        }
        case "table:deleteRow": {
          if (!current.canEdit || !current.data) throw new Error("You don't have permission to edit this table");
          if (typeof args.rowId !== "string" || !UUID_RE.test(args.rowId)) throw new Error("Invalid rowId");
          await tableService.deleteRow(current.data, tableId, args.rowId);
          await current.onReload();
          return reply({ id, result: { ok: true } });
        }
        case "openRow": {
          if (typeof args.rowId === "string" && UUID_RE.test(args.rowId)) {
            if (current.onOpenRow) current.onOpenRow(args.rowId);
            else openPage(args.rowId, "full");
          }
          return;
        }
        case "log": {
          if (typeof args.message === "string" && args.level === "error") {
            setRuntimeError(args.message);
          }
          return;
        }
      }
    }

    function onMessage(event: MessageEvent) {
      if (event.source !== target()) return;
      const message = event.data as BridgeMessage | null;
      if (!message || message.source !== TABLE_BRIDGE_SOURCE) return;
      answer(message).catch((reason) => {
        const msg = errorMessage(reason);
        setRuntimeError(msg);
        if (message.id !== undefined) reply({ id: message.id, error: msg });
      });
    }

    window.addEventListener("message", onMessage);
    return () => {
      window.removeEventListener("message", onMessage);
      wanted.clear();
      for (const subscription of subscriptions.values()) subscription.stop();
      subscriptions.clear();
    };
  }, [tableId, viewId, page, openPage]);

  return (
    <div className="html-table-view">
      {editing && canEditView && (
        <HtmlTableViewEditor
          saved={html}
          pending={pending}
          onCancel={onCloseEditor}
          onSave={async (nextHtml) => {
            await onSaveHtml(nextHtml);
            onCloseEditor();
          }}
        />
      )}
      {runtimeError && (
        <div className="view-settings-error html-table-view-error" role="alert">
          <span>{runtimeError}</span>
          <button type="button" onClick={() => setRuntimeError(null)}>Dismiss</button>
        </div>
      )}
      <div
        ref={box}
        className={`html-frame${ready ? " is-ready" : " is-pending"}`}
        style={{ height: liveHeight ?? customHeight ?? autoHeight }}
      >
        {page !== null && (
          <iframe
            ref={frame}
            title={viewName || "HTML table view"}
            sandbox="allow-scripts allow-forms"
            srcDoc={page}
          />
        )}
      </div>
      <FrameResizeHandle
        currentHeight={liveHeight ?? customHeight ?? autoHeight}
        hasFixedHeight={customHeight !== null}
        disabled={pending}
        onLiveHeight={setLiveHeight}
        onCommitHeight={setCustomHeight}
        onResetHeight={() => setCustomHeight(null)}
      />
    </div>
  );
}

function HtmlTableViewEditor({
  saved,
  pending,
  onCancel,
  onSave,
}: {
  saved: string;
  pending: boolean;
  onCancel: () => void;
  onSave: (html: string) => Promise<void>;
}) {
  const [draft, setDraft] = React.useState(saved.trim() === "" ? DEFAULT_HTML_TABLE_VIEW : saved);
  const [error, setError] = React.useState<string | null>(null);

  return (
    <form
      className="html-block-editor html-table-view-editor"
      onSubmit={(event) => {
        event.preventDefault();
        setError(null);
        onSave(draft).catch((reason) => setError(errorMessage(reason)));
      }}
    >
      <textarea
        aria-label="HTML view code"
        spellCheck={false}
        value={draft}
        disabled={pending}
        onChange={(event) => setDraft(event.currentTarget.value)}
      />
      <p className="html-block-help">{TABLE_API_HELP}</p>
      <p className="html-block-help">{THEME_HELP}</p>
      {error && <p className="view-settings-error" role="alert">{error}</p>}
      <div className="html-block-actions">
        <button
          type="button"
          disabled={pending}
          onClick={() => setDraft(DEFAULT_HTML_TABLE_VIEW)}
        >
          Reset starter
        </button>
        <button type="button" disabled={pending} onClick={onCancel}>Cancel</button>
        <button type="submit" className="view-query-save" disabled={pending}>Save</button>
      </div>
    </form>
  );
}
