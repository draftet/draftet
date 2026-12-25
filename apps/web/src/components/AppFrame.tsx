import React from "react";
import { BRIDGE_SOURCE, appDocument } from "../appBridge.mjs";
import { cageFrameDocument } from "../htmlFrame.mjs";
import { useAppStore } from "../appStore";
import { usePageOpening } from "../pageOpening";
import { appCallService, errorMessage, fileService, liveFunction, peopleService, tableService, type AppDescription } from "../services";
import { FrameResizeHandle, appTheme, useFrameSizing, useFrameThemeSync } from "./HtmlPage";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function extractFileAssetId(raw: unknown): string | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (UUID_RE.test(trimmed)) return trimmed;
  if (trimmed.startsWith("file:") && UUID_RE.test(trimmed.slice(5))) return trimmed.slice(5);
  const match = /^\/api\/files\/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})(?:[?#].*)?$/i.exec(trimmed);
  return match ? match[1] : null;
}

type Message = {
  source: string;
  id?: number;
  method?: string;
  args?: {
    name?: unknown;
    args?: unknown;
    offline?: unknown;
    rowId?: unknown;
    query?: unknown;
    fileId?: unknown;
    type?: unknown;
    bytes?: unknown;
    uploadToken?: unknown;
  };
};

/**
 * An app's UI bundle in a sandboxed frame without network access (`appBridge.mjs`), and the
 * page's side of its bridge: function queries, subscriptions, and mutations go to the server,
 * running with the app's service user and `ctx.auth` set to the current viewer (`Backend.Apps`).
 */
export function AppFrame({
  appId,
  embedBlockId,
  html,
  entry = "main",
  props,
  canEdit = false,
  canManage = false,
  groups,
  allowExternalImages = false,
  minHeight = 40,
  fixedHeight,
  resizable = false,
  hasFixedHeight = false,
  disabled = false,
  fullHeight = false,
  onLiveHeight,
  onCommitHeight,
  onResetHeight,
}: {
  appId: string;
  embedBlockId?: string;
  html: string;
  entry?: string;
  props?: Record<string, unknown>;
  canEdit?: boolean;
  canManage?: boolean;
  groups?: readonly { id: string; name: string }[];
  allowExternalImages?: boolean;
  minHeight?: number;
  fixedHeight?: number | null;
  resizable?: boolean;
  hasFixedHeight?: boolean;
  disabled?: boolean;
  fullHeight?: boolean;
  onLiveHeight?: (next: number | null) => void;
  onCommitHeight?: (next: number) => void;
  onResetHeight?: () => void;
}) {
  const frame = React.useRef<HTMLIFrameElement>(null);
  const box = React.useRef<HTMLDivElement>(null);
  const auth = useAppStore((state) => state.auth);
  const openPage = usePageOpening((state) => state.openPage);

  const activeAccount = auth.accounts.find((account) => account.id === auth.activeWorkspaceUserId) ?? null;
  const activeAvatar = (activeAccount as { avatar?: string | null } | null)?.avatar ?? null;
  const groupsKey = JSON.stringify(groups ?? []);
  const stableGroups = React.useMemo(() => JSON.parse(groupsKey) as { id: string; name: string }[], [groupsKey]);
  const user = React.useMemo(
    () =>
      auth.actorId
        ? {
            id: auth.actorId,
            name: activeAccount?.name || "",
            email: activeAccount?.email || undefined,
            avatar: activeAvatar,
            canEdit,
            canManage,
            groups: stableGroups,
          }
        : null,
    [auth.actorId, activeAccount?.name, activeAccount?.email, activeAvatar, canEdit, canManage, stableGroups],
  );
  const propsKey = JSON.stringify(props ?? {});
  const stableProps = React.useMemo(() => JSON.parse(propsKey) as Record<string, unknown>, [propsKey]);

  const [page, setPage] = React.useState<string | null>(null);
  const { height: autoHeight, ready } = useFrameSizing(frame, minHeight, page);
  React.useLayoutEffect(
    () =>
      setPage(
        cageFrameDocument(
          appDocument(html, appTheme(box.current), { user, props: stableProps, entry, allowExternalImages }),
          { allowExternalImages },
        ),
      ),
    [html, user, stableProps, entry, allowExternalImages],
  );
  useFrameThemeSync(frame, box, page !== null);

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
        target()?.postMessage({ source: BRIDGE_SOURCE, batch }, "*");
      });
    };

    const once = <T,>(start: (resolve: (value: T) => void, reject: (reason: string) => void) => () => void) =>
      new Promise<T>((resolve, reject) => {
        let stop = () => {};
        let done = false;
        const finish = (settle: () => void) => {
          if (done) return;
          done = true;
          queueMicrotask(() => stop());
          settle();
        };
        stop = start(
          (value) => finish(() => resolve(value)),
          (reason) => finish(() => reject(new Error(reason))),
        );
      });

    async function answer(message: Message) {
      const { id, method, args = {} } = message;
      switch (method) {
        case "fn:query": {
          if (typeof args.name !== "string") throw new Error("A function has a name");
          const result = await once<unknown>((resolve, reject) =>
            liveFunction(appId, args.name as string, args.args ?? {}, resolve, reject, embedBlockId),
          );
          return reply({ id, result });
        }
        case "fn:subscribe": {
          if (id === undefined) return;
          if (typeof args.name !== "string") throw new Error("A function has a name");
          wanted.add(id);
          subscriptions.get(id)?.stop();
          const stop = liveFunction(
            appId,
            args.name,
            args.args ?? {},
            (result) => reply({ subscription: id, result }),
            (reason) => reply({ subscription: id, error: reason }),
            embedBlockId,
          );
          if (!wanted.has(id)) {
            stop();
            return;
          }
          subscriptions.set(id, { stop });
          return;
        }
        case "fn:mutation": {
          if (typeof args.name !== "string") throw new Error("A function has a name");
          const result = await appCallService.mutate(appId, args.name, args.args ?? {}, embedBlockId, { offline: args.offline === true });
          return reply({ id, result });
        }
        case "fn:action": {
          if (typeof args.name !== "string") throw new Error("A function has a name");
          const result = await appCallService.action(appId, args.name, args.args ?? {}, embedBlockId);
          return reply({ id, result });
        }
        case "app:listUsers": {
          const workspaceId = useAppStore.getState().auth.workspaceId;
          if (!workspaceId) return reply({ id, result: [] });
          const query = typeof args.query === "string" ? args.query : "";
          const people = await peopleService.search(workspaceId, embedBlockId ?? appId, query);
          return reply({ id, result: people });
        }
        case "app:resolveFile": {
          const fileId = extractFileAssetId(args.fileId);
          if (!fileId) return reply({ id, result: null });
          const info = await fileService.getFileUrl(fileId, { embedBlockId });
          if (info.byteSize > 25 * 1024 * 1024) {
            throw new Error("File is too large to resolve into frame memory (max 25 MB)");
          }
          const response = await fetch(info.url);
          if (!response.ok) throw new Error("Failed to load file");
          const bytes = await response.arrayBuffer();
          return reply({ id, result: { bytes, contentType: info.contentType || "application/octet-stream" } });
        }
        case "app:uploadFile": {
          const raw = args.bytes;
          const part: BlobPart | null =
            raw instanceof ArrayBuffer
              ? raw
              : ArrayBuffer.isView(raw)
                ? new Uint8Array(raw.buffer, raw.byteOffset, raw.byteLength).slice()
                : null;
          if (!part) throw new Error("uploadFile requires file bytes");
          const filename = typeof args.name === "string" && args.name.trim() ? args.name.trim() : "image";
          const contentType = typeof args.type === "string" ? args.type : "";
          const uploadToken = typeof args.uploadToken === "string" && args.uploadToken ? args.uploadToken : undefined;
          const file = new File([part], filename, contentType ? { type: contentType } : undefined);
          const uploaded = await fileService.uploadAppImage(appId, file, embedBlockId, uploadToken);
          return reply({ id, result: uploaded });
        }
        case "unsubscribe":
          if (id !== undefined) {
            wanted.delete(id);
            subscriptions.get(id)?.stop();
            subscriptions.delete(id);
          }
          return;
        case "openRow":
          if (typeof args.rowId === "string" && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(args.rowId)) {
            openPage(args.rowId, "full");
          }
          return;
      }
    }

    function onMessage(event: MessageEvent) {
      if (event.source !== target()) return;
      const message = event.data as Message | null;
      if (!message || message.source !== BRIDGE_SOURCE) return;
      answer(message).catch((reason) => {
        const msg = errorMessage(reason);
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
  }, [appId, embedBlockId, page, openPage]);

  const displayHeight = fixedHeight ?? Math.max(minHeight, autoHeight);

  return (
    <>
      <div
        ref={box}
        className={`html-frame${ready ? " is-ready" : " is-pending"}${fullHeight ? " is-full-height" : ""}`}
        style={fullHeight ? { minHeight: Math.max(minHeight, autoHeight) } : { height: displayHeight }}
      >
        {page !== null && <iframe ref={frame} title="App" sandbox="allow-scripts allow-forms" srcDoc={page} />}
      </div>
      {resizable && onLiveHeight && onCommitHeight && onResetHeight && (
        <FrameResizeHandle
          currentHeight={displayHeight}
          hasFixedHeight={hasFixedHeight}
          disabled={disabled}
          onLiveHeight={onLiveHeight}
          onCommitHeight={onCommitHeight}
          onResetHeight={onResetHeight}
        />
      )}
    </>
  );
}

/** Loads an app's description (`Backend.Apps.describe/3`). `reloadKey` reloads when it changes. */
export function useAppDescription(appId: string | null, reloadKey = "", embedBlockId?: string) {
  const [app, setApp] = React.useState<AppDescription | null>(null);
  const [error, setError] = React.useState<string | null>(null);

  React.useEffect(() => {
    if (!appId) {
      setApp(null);
      setError(null);
      return;
    }
    let active = true;
    tableService.describeApp(appId, embedBlockId).then(
      (loaded) => {
        if (!active) return;
        setApp(loaded);
        setError(null);
      },
      (reason) => {
        if (!active) return;
        setApp(null);
        setError(errorMessage(reason));
      },
    );
    return () => {
      active = false;
    };
  }, [appId, reloadKey, embedBlockId]);

  return { app, error };
}
